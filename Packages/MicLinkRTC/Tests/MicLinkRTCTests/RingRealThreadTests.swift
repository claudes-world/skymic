// SPDX-License-Identifier: MIT

import CMicLinkRT
import Darwin
import Foundation
import XCTest

@testable import MicLinkRTC

private struct SendableRef: @unchecked Sendable {
    let raw: OpaquePointer
    init(_ raw: OpaquePointer) { self.raw = raw }
}

/// Real-thread SPSC ring tests covering wraparound, tagged samples, hostTime interpolation,
/// constant max-recent-request refill,, 5, 6, 9, 12, zero RT allocations, and RT policy fallback.
final class RingRealThreadTests: XCTestCase {

    private static func spawnJoinableThread(_ body: @escaping @Sendable () -> Void) -> pthread_t {
        final class Box { let fn: () -> Void; init(_ fn: @escaping () -> Void) { self.fn = fn } }
        let raw = Unmanaged.passRetained(Box(body)).toOpaque()
        var tid: pthread_t?
        let rc = pthread_create(&tid, nil, { ptr in Unmanaged<Box>.fromOpaque(ptr).takeRetainedValue().fn(); return nil }, raw)
        precondition(rc == 0 && tid != nil, "pthread_create failed: \(rc)")
        return tid!
    }

    func testCaptureRingRealThreadsWraparoundAndHostTimeInterpolation() {
        let ring = SendableRef(cmic_capture_ring_create(48_000, 1))
        defer { cmic_capture_ring_destroy(ring.raw) }
        cmic_capture_ring_set_accepting(ring.raw, true)

        let totalTargetFrames = 60_000
        let chunkSizes = [128, 256, 384, 512, 192, 480]
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let numer = tb.numer, denom = tb.denom
        let nsToTicks: @Sendable (UInt64) -> UInt64 = { ($0 * UInt64(denom)) / UInt64(numer) }
        let baseHostTime: UInt64 = 10_000_000_000

        let producerDone = SendableRef(cmic_atomic_bool_create(false))
        defer { cmic_atomic_bool_destroy(producerDone.raw) }

        let prodThread = Self.spawnJoinableThread {
            var produced = 0, step = 0
            var buf = [Int16](repeating: 0, count: 512)
            while produced < totalTargetFrames {
                let n = min(chunkSizes[step % chunkSizes.count], totalTargetFrames - produced)
                step += 1
                for i in 0..<n { buf[i] = Int16(truncatingIfNeeded: (produced + i) & 0x7FFF) }
                let chunkHostTime = baseHostTime + nsToTicks(UInt64(produced) * 1_000_000_000 / 48_000)
                while (4096 - cmic_capture_ring_available(ring.raw)) < UInt64(n) { usleep(200) }
                buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring.raw, $0.baseAddress!, UInt32(n), 48_000, 1, chunkHostTime) }
                produced += n
            }
            cmic_atomic_bool_store(producerDone.raw, true)
            cmic_capture_ring_notify_mailbox(ring.raw)
        }

        var consumed = 0, out = [Int16](repeating: 0, count: 480), maxHostErrorTicks: UInt64 = 0, sampleErrors = 0
        while consumed + 480 <= totalTargetFrames {
            var startPos: UInt64 = 0, hostTime: UInt64 = 0, minEp: UInt64 = 0
            let popped = out.withUnsafeMutableBufferPointer { cmic_capture_ring_pop(ring.raw, $0.baseAddress!, 480, 1, &startPos, &hostTime, &minEp) }
            if !popped { cmic_capture_ring_wait(ring.raw, 480, 5_000_000); continue }
            XCTAssertEqual(startPos, UInt64(consumed))
            XCTAssertEqual(minEp, 1)
            for i in 0..<480 where out[i] != Int16(truncatingIfNeeded: (consumed + i) & 0x7FFF) { sampleErrors += 1 }
            let expectedTicks = baseHostTime + nsToTicks(UInt64(consumed) * 1_000_000_000 / 48_000)
            let diff = hostTime > expectedTicks ? (hostTime - expectedTicks) : (expectedTicks - hostTime)
            if diff > maxHostErrorTicks { maxHostErrorTicks = diff }
            consumed += 480
        }

        pthread_join(prodThread, nil)
        XCTAssertEqual(sampleErrors, 0)
        XCTAssertEqual(cmic_capture_ring_overrun_count(ring.raw), 0)
        XCTAssertEqual(cmic_capture_ring_signal_errors(ring.raw), 0)
        XCTAssertLessThanOrEqual(maxHostErrorTicks, nsToTicks(20_000))
    }

    /// rule test: producer reservation cursor + per-chunk auth_epoch exclude in-progress
    /// earlier chunks and boundary-spanning frames from a newly opened consumer.
    func testCaptureReservationCursorAndAuthEpochExcludeSpanningAndEarlierChunks() {
        let ring = cmic_capture_ring_create(48_000, 1)
        defer { cmic_capture_ring_destroy(ring) }
        cmic_capture_ring_set_accepting(ring, true)

        // Chunk 1 pushed at auth_epoch 1 (240 frames)
        let preSamples = [Int16](repeating: 111, count: 240)
        preSamples.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 240, 48_000, 1, 1000) }
        XCTAssertEqual(cmic_capture_ring_reserve_pos(ring), 240)
        XCTAssertEqual(cmic_capture_ring_write_pos(ring), 240)

        // Consumer 2 opens now: bumps auth_epoch to 2 and records reserve_pos = 240!
        let newEpoch = cmic_capture_ring_bump_auth_epoch(ring)
        XCTAssertEqual(newEpoch, 2)
        let c2MinPos = cmic_capture_ring_reserve_pos(ring)
        XCTAssertEqual(c2MinPos, 240)

        // Chunk 2 pushed at auth_epoch 2 (240 frames) -> completes a 480-frame window spanning [0..480)!
        let postSamples = [Int16](repeating: 222, count: 480)
        postSamples.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 240, 48_000, 1, 2000) }

        var out = [Int16](repeating: 0, count: 480)
        var sp: UInt64 = 0, ht: UInt64 = 0, minEp: UInt64 = 0
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_capture_ring_pop(ring, $0.baseAddress!, 480, 1, &sp, &ht, &minEp) })
        XCTAssertEqual(sp, 0)
        XCTAssertEqual(minEp, 1, "Spanning frame MUST carry minimum chunk auth_epoch (1), excluding Consumer 2 (minAuthEpoch=2)")
        XCTAssertLessThan(sp, c2MinPos)

        // Chunk 3 pushed purely at auth_epoch 2 (480 frames) -> accepted for Consumer 2!
        postSamples.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 480, 48_000, 1, 3000) }
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_capture_ring_pop(ring, $0.baseAddress!, 480, 1, &sp, &ht, &minEp) })
        XCTAssertEqual(sp, 480)
        XCTAssertEqual(minEp, 2, "Post-opening frame MUST carry auth_epoch 2")
        XCTAssertGreaterThanOrEqual(sp, c2MinPos)
    }

    /// rule test: timestamp ring enforces 256-entry capacity on tiny (<16 frame) chunks
    /// and advances `ts_read_idx` on `discard_to` across repeated discard cycles (TSan-clean).
    func testCaptureTimestampRingCapacityAndDiscardCyclesWithSmallChunks() {
        let ring = cmic_capture_ring_create(48_000, 1)
        defer { cmic_capture_ring_destroy(ring) }
        cmic_capture_ring_set_accepting(ring, true)

        let tiny = [Int16](repeating: 7, count: 8) // 8 frames * 256 = 2048 < 4096 PCM cap!
        for cycle in 0..<10 {
            let overrunsBefore = cmic_capture_ring_overrun_count(ring)
            for i in 0..<256 {
                tiny.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 8, 48_000, 1, UInt64(cycle * 1000 + i)) }
            }
            XCTAssertEqual(cmic_capture_ring_ts_used(ring), 256, "Cycle \(cycle): 256 tiny chunks fill ts ring")
            XCTAssertEqual(cmic_capture_ring_overrun_count(ring), overrunsBefore, "Cycle \(cycle): 256 chunks must fit cleanly")

            // 257th tiny chunk MUST trigger metadata overrun instead of overwriting unread ts[0]!
            tiny.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 8, 48_000, 1, 999_999) }
            XCTAssertEqual(cmic_capture_ring_overrun_count(ring), overrunsBefore + 1, "Cycle \(cycle): 257th chunk must overrun ts ring")
            XCTAssertTrue(cmic_capture_ring_consume_overrun_pending(ring))
            XCTAssertEqual(cmic_capture_ring_ts_used(ring), 256)

            // Discard all PCM -> must also reclaim all 256 timestamp entries!
            cmic_capture_ring_discard_to(ring, cmic_capture_ring_write_pos(ring))
            XCTAssertEqual(cmic_capture_ring_ts_used(ring), 0, "Cycle \(cycle): discard_to must advance ts_read_idx to 0 used")
            XCTAssertEqual(cmic_capture_ring_available(ring), 0)
        }

        // Real-thread concurrent tiny-chunk push + pop + discard under TSan (zero data race on cmic_ts_chunk_t).
        let rRef = SendableRef(ring)
        let stop = SendableRef(cmic_atomic_bool_create(false))
        defer { cmic_atomic_bool_destroy(stop.raw) }
        let prod = Self.spawnJoinableThread {
            let chunk = [Int16](repeating: 13, count: 8)
            var t: UInt64 = 1
            while !cmic_atomic_bool_load(stop.raw) {
                chunk.withUnsafeBufferPointer { cmic_capture_ring_push(rRef.raw, $0.baseAddress!, 8, 48_000, 1, t) }
                t &+= 1
                if (t & 0x3F) == 0 { sched_yield() }
            }
        }
        var out = [Int16](repeating: 0, count: 64)
        for iter in 0..<200 {
            if cmic_capture_ring_consume_overrun_pending(ring) || (iter % 15 == 0) {
                cmic_capture_ring_discard_to(ring, cmic_capture_ring_write_pos(ring))
            } else {
                var sp: UInt64 = 0, ht: UInt64 = 0, ep: UInt64 = 0
                _ = out.withUnsafeMutableBufferPointer { cmic_capture_ring_pop(ring, $0.baseAddress!, 64, 1, &sp, &ht, &ep) }
            }
            usleep(100)
        }
        cmic_atomic_bool_store(stop.raw, true)
        pthread_join(prod, nil)
    }

    /// rule test: external callers can only suspend (closed immediately, fail-closed);
    /// worker alone writes active route idempotently from machine state and restores after superseded close.
    func testPlayoutExternalSuspendAndWorkerIdempotentRouteSync() {
        let ring = cmic_playout_ring_create(48_000, 2)
        defer { cmic_playout_ring_destroy(ring) }
        let revA = cmic_atomic_bool_create(false), suspA = cmic_atomic_u64_create(0)
        defer { cmic_atomic_bool_destroy(revA); cmic_atomic_u64_destroy(suspA) }
        let t0: UInt64 = 1_000_000_000
        cmic_playout_ring_set_device_running(ring, true, t0)

        // Worker opens route 1
        cmic_playout_ring_sync_route(ring, 1, revA, suspA, 0, t0)
        XCTAssertTrue(cmic_playout_ring_is_route_open(ring, 1))
        let buf = [Int16](repeating: 1111, count: 480 * 2)
        var out = [Int16](repeating: 0, count: 256 * 2)
        let d0 = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertTrue(buf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, revA, suspA, 0, d0, t0, t0) })

        // Suspending UNROUTED peer 2 must NOT silence routed peer 1!
        cmic_playout_ring_suspend(ring, 2)
        XCTAssertTrue(cmic_playout_ring_is_route_open(ring, 1))
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 5_000_000) })
        XCTAssertEqual(out[0], 1111)

        // External caller suspends peer 1 -> CLOSED AT ONCE (fail closed) even before worker runs!
        _ = cmic_atomic_u64_add_fetch(suspA, 1)
        cmic_playout_ring_suspend(ring, 1)
        XCTAssertFalse(cmic_playout_ring_is_route_open(ring, 1))
        XCTAssertFalse(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 10_000_000) })
        XCTAssertEqual(out[0], 0, "External suspend must immediately output silence")
        XCTAssertFalse(buf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, revA, suspA, 0, cmic_playout_ring_discontinuity_epoch(ring), t0 + 10_000_000, t0 + 10_000_000) })

        // Worker sync with stale appliedSuspendSeq=0 stays closed while suspendSeq=1 is unprocessed!
        cmic_playout_ring_sync_route(ring, 1, revA, suspA, 0, t0 + 11_000_000)
        XCTAssertFalse(cmic_playout_ring_is_route_open(ring, 1))

        // Once superseded close is processed (appliedSuspendSeq catches up to 1), worker sync reopens idempotently!
        cmic_playout_ring_sync_route(ring, 1, revA, suspA, 1, t0 + 12_000_000)
        XCTAssertTrue(cmic_playout_ring_is_route_open(ring, 1))
        let d1 = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertTrue(buf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, revA, suspA, 1, d1, t0 + 12_000_000, t0 + 12_000_000) })
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 15_000_000) })
        XCTAssertEqual(out[0], 1111, "Idempotent worker sync must restore audio cleanly")
    }

    /// M4 rule test: missing first callback triggers stall detection from device-start baseline,
    /// confirmed gaps reject stale buffered PCM on the first resumed callback even before worker runs,
    /// discontinuity_epoch rejects any in-flight pull snapshotted before the gap/flush/restart, and
    /// slow pulls exceeding stale threshold are rejected.
    func testPlayoutCoreAudioGapRejectsStalePCMAndDetectsMissingFirstCallback() {
        let ring = cmic_playout_ring_create(48_000, 2)
        defer { cmic_playout_ring_destroy(ring) }
        cmic_playout_ring_set_stall_threshold_ns(ring, 50_000_000) // 50 ms
        let t0: UInt64 = 10_000_000_000

        // 1. Device starts at t0, prefilled at t0, NO first callback arrives -> stalled by t0 + 60 ms!
        cmic_playout_ring_set_device_running(ring, true, t0)
        cmic_playout_ring_sync_route(ring, 1, nil, nil, 0, t0)
        let oldBuf = [Int16](repeating: 1111, count: 480 * 2)
        let freshBuf = [Int16](repeating: 2222, count: 480 * 2)
        var out = [Int16](repeating: 99, count: 256 * 2)
        let d0 = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertTrue(oldBuf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d0, t0, t0) })
        XCTAssertFalse(cmic_playout_ring_is_ca_stalled(ring, t0 + 20_000_000))
        XCTAssertTrue(cmic_playout_ring_is_ca_stalled(ring, t0 + 60_000_000), "Missing first callback must trigger stall from start baseline")

        // First callback arriving late at t0 + 60 ms BEFORE worker flushes must reject stale 1111!
        let okLateFirst = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 60_000_000) }
        XCTAssertFalse(okLateFirst, "First delayed callback after >50 ms must reject stale buffered PCM")
        XCTAssertTrue(out.allSatisfy { $0 == 0 }, "Must output silence instead of stale 1111")
        XCTAssertEqual(cmic_playout_ring_effective_available(ring), 0, "Stale buffered PCM must be flushed")
        let dAfterFirstGap = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertGreaterThan(dAfterFirstGap, d0, "M4: confirmed gap flush must advance discontinuity_epoch")
        // Late pull that snapshotted d0 before the gap MUST be rejected!
        XCTAssertFalse(oldBuf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d0, t0 + 55_000_000, t0 + 61_000_000) }, "M4: pull with pre-gap discontinuity_epoch must be rejected")
        // Pull whose acquisition duration exceeded 50 ms MUST be rejected even with current discontinuity_epoch!
        XCTAssertFalse(oldBuf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, dAfterFirstGap, t0, t0 + 61_000_000) }, "M4: pull older than stale threshold must be rejected")

        // 2. Normal playback at t0 + 65 ms -> plays fresh 2222!
        XCTAssertTrue(freshBuf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, dAfterFirstGap, t0 + 61_000_000, t0 + 61_000_000) })
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 65_000_000) })
        XCTAssertEqual(out[0], 2222)

        // 3. Another >50 ms gap (suspension!) while 1111 sits buffered -> first resumed callback rejects 1111!
        let dBeforeGap2 = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertTrue(oldBuf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, dBeforeGap2, t0 + 66_000_000, t0 + 66_000_000) })
        let okAfterGap = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 200_000_000) }
        XCTAssertFalse(okAfterGap, "First resumed callback after >50 ms gap must reject stale buffered PCM")
        XCTAssertTrue(out.allSatisfy { $0 == 0 })
        XCTAssertEqual(cmic_playout_ring_effective_available(ring), 0)
        XCTAssertGreaterThan(cmic_playout_ring_discontinuity_epoch(ring), dBeforeGap2)

        // 4. Stop & restart resets callback history (`last_pop_ns == 0`) and advances discontinuity_epoch.
        let dBeforeStop = cmic_playout_ring_discontinuity_epoch(ring)
        cmic_playout_ring_set_device_running(ring, false, t0 + 210_000_000)
        XCTAssertEqual(cmic_playout_ring_last_pop_ns(ring), 0)
        XCTAssertGreaterThan(cmic_playout_ring_discontinuity_epoch(ring), dBeforeStop)
        cmic_playout_ring_set_device_running(ring, true, t0 + 500_000_000)
        XCTAssertEqual(cmic_playout_ring_last_pop_ns(ring), 0)
        XCTAssertFalse(cmic_playout_ring_is_ca_stalled(ring, t0 + 510_000_000))
    }

    /// C7 rule test: producer overwrite capacity uses physical `read_pos` (not logical `flush_pos`),
    /// preventing wraparound onto storage an earlier callback may still be copying until `pop` acknowledges it.
    func testC7PlayoutOverwriteCapacityUsesPhysicalReadPosUntilCallbackAcknowledges() {
        let ring = cmic_playout_ring_create(48_000, 2)
        defer { cmic_playout_ring_destroy(ring) }
        let t0: UInt64 = 10_000_000_000
        cmic_playout_ring_set_device_running(ring, true, t0)
        cmic_playout_ring_sync_route(ring, 1, nil, nil, 0, t0)
        let buf = [Int16](repeating: 3333, count: 480 * 2)
        var out = [Int16](repeating: 99, count: 256 * 2)

        // 8 * 480 = 3840 frames pushed & flushed with zero pop -> effective_available == 0, phys_used == 3840.
        for i in 0..<8 {
            let d = cmic_playout_ring_discontinuity_epoch(ring)
            let ts = t0 + UInt64(i) * 1_000_000
            XCTAssertTrue(buf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d, ts, ts) }, "Push #\(i) should fit in 4096-frame ring")
            _ = cmic_playout_ring_flush(ring)
            XCTAssertEqual(cmic_playout_ring_effective_available(ring), 0)
        }
        // 9th push of 480 would wrap past physical read_pos (3840 + 480 = 4320 > 4096) -> MUST FAIL until callback acks!
        let d9 = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertFalse(buf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d9, t0 + 9_000_000, t0 + 9_000_000) }, "C7: push must not overwrite unacknowledged flushed storage")

        // Callback runs, outputs silence (flushed), and acknowledges read_pos = flush_pos (3840)!
        XCTAssertFalse(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 10_000_000) })
        XCTAssertTrue(out.allSatisfy { $0 == 0 })

        // Now the 9th push succeeds cleanly and subsequent pop delivers fresh audio!
        let dAfterAck = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertTrue(buf.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, 1, nil, nil, 0, dAfterAck, t0 + 11_000_000, t0 + 11_000_000) })
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 15_000_000) })
        XCTAssertEqual(out[0], 3333)
        // Drain remaining 224 frames and verify span ring capacity (256 spans) also protects unread/unacked spans!
        _ = cmic_playout_ring_flush(ring)
        XCTAssertFalse(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 20_000_000) })
        XCTAssertEqual(cmic_playout_ring_span_used(ring), 0)
        let tiny = [Int16](repeating: 5555, count: 8 * 2)
        for i in 0..<256 {
            let d = cmic_playout_ring_discontinuity_epoch(ring)
            let ts = t0 + 21_000_000 + UInt64(i) * 10_000
            XCTAssertTrue(tiny.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 8, 2, 1, nil, nil, 0, d, ts, ts) }, "Tiny span #\(i) should fit in 256-entry span ring")
            _ = cmic_playout_ring_flush(ring)
        }
        XCTAssertEqual(cmic_playout_ring_span_used(ring), 256)
        let dSpanFull = cmic_playout_ring_discontinuity_epoch(ring)
        XCTAssertFalse(tiny.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 8, 2, 1, nil, nil, 0, dSpanFull, t0 + 25_000_000, t0 + 25_000_000) }, "M4/C7: 257th span must fail until pop acknowledges span_read_idx")
        XCTAssertFalse(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 26_000_000) })
        XCTAssertEqual(cmic_playout_ring_span_used(ring), 0)
        XCTAssertTrue(tiny.withUnsafeBufferPointer { cmic_playout_ring_push(ring, $0.baseAddress!, 8, 2, 1, nil, nil, 0, cmic_playout_ring_discontinuity_epoch(ring), t0 + 27_000_000, t0 + 27_000_000) })

        // Real-thread concurrent push+flush vs pop wraparound under TSan (zero data race on pcm[]).
        let rRef = SendableRef(ring), stop = SendableRef(cmic_atomic_bool_create(false))
        defer { cmic_atomic_bool_destroy(stop.raw) }
        let prod = Self.spawnJoinableThread {
            let chunk = [Int16](repeating: 4444, count: 480 * 2)
            var n = 0
            while !cmic_atomic_bool_load(stop.raw) {
                let ts = cmic_monotonic_now_ns(), d = cmic_playout_ring_discontinuity_epoch(rRef.raw)
                _ = chunk.withUnsafeBufferPointer { cmic_playout_ring_push(rRef.raw, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d, ts, ts) }
                n += 1
                if (n & 3) == 0 { _ = cmic_playout_ring_flush(rRef.raw) }
                if (n & 15) == 0 { sched_yield() }
            }
        }
        cmic_playout_ring_set_device_running(ring, true, cmic_monotonic_now_ns())
        for _ in 0..<400 {
            _ = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, cmic_monotonic_now_ns()) }
            usleep(100)
        }
        cmic_atomic_bool_store(stop.raw, true)
        pthread_join(prod, nil)
    }

    /// M4 deterministic test 1: stop producer IMMEDIATELY BEFORE `write_pos` is published,
    /// let the Core Audio gap and flush happen, then let producer publish stale span -> reader drops it as silence.
    func testM4StopProducerImmediatelyBeforeWritePosPublishDropsStaleSpanAsSilence() {
        final class HookGate: @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let fired = CMicAtomicBool(false)
        }
        let ring = SendableRef(cmic_playout_ring_create(48_000, 2))
        defer { cmic_playout_ring_destroy(ring.raw) }
        cmic_playout_ring_set_stall_threshold_ns(ring.raw, 50_000_000) // 50 ms
        let t0: UInt64 = 10_000_000_000
        cmic_playout_ring_set_device_running(ring.raw, true, t0)
        cmic_playout_ring_sync_route(ring.raw, 1, nil, nil, 0, t0)

        var out = [Int16](repeating: 99, count: 256 * 2)
        // Initial callback establishes last_pop_ns = t0 + 5 ms.
        _ = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 5_000_000) }

        let gate = HookGate()
        let gatePtr = Unmanaged.passRetained(gate).toOpaque()
        defer {
            cmic_playout_ring_set_test_hooks(ring.raw, nil, nil, nil, nil)
            Unmanaged<HookGate>.fromOpaque(gatePtr).release()
        }
        let preHook: cmic_playout_test_hook_t = { raw in
            guard let raw else { return }
            let g = Unmanaged<HookGate>.fromOpaque(raw).takeUnretainedValue()
            if !g.fired.exchange(true) {
                g.entered.signal()
                _ = g.release.wait(timeout: .now() + .seconds(15))
            }
        }
        cmic_playout_ring_set_test_hooks(ring.raw, preHook, nil, nil, gatePtr)

        let dBeforeGap = cmic_playout_ring_discontinuity_epoch(ring.raw)
        let prodResult = SendableRef(cmic_atomic_bool_create(false))
        defer { cmic_atomic_bool_destroy(prodResult.raw) }
        let prod = Self.spawnJoinableThread {
            let stale = [Int16](repeating: 1111, count: 480 * 2)
            let ok = stale.withUnsafeBufferPointer {
                cmic_playout_ring_push(ring.raw, $0.baseAddress!, 480, 2, 1, nil, nil, 0, dBeforeGap, t0 + 6_000_000, t0 + 6_000_000)
            }
            cmic_atomic_bool_store(prodResult.raw, ok)
        }

        // Wait until producer has written PCM + span metadata and is paused IMMEDIATELY BEFORE write_pos publication!
        XCTAssertEqual(gate.entered.wait(timeout: .now() + .seconds(15)), .success)

        // Core Audio gap (>50 ms) happens and resumed callback flushes (advancing discontinuity_epoch, flush_pos stays at old write_pos)!
        out = [Int16](repeating: 99, count: 256 * 2)
        let okGap = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 80_000_000) }
        XCTAssertFalse(okGap)
        XCTAssertTrue(out.allSatisfy { $0 == 0 }, "Gap callback must output silence")
        let dAfterGap = cmic_playout_ring_discontinuity_epoch(ring.raw)
        XCTAssertGreaterThan(dAfterGap, dBeforeGap)

        // Release producer so it publishes write_pos for its pre-gap span (epoch dBeforeGap != dAfterGap)!
        gate.release.signal()
        pthread_join(prod, nil)
        cmic_playout_ring_set_test_hooks(ring.raw, nil, nil, nil, nil)

        // Normal post-gap callback (5 ms later, NOT a stale gap): MUST drop the stale-epoch span as silence!
        out = [Int16](repeating: 99, count: 256 * 2)
        let okAfterPublish = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 85_000_000) }
        XCTAssertFalse(okAfterPublish, "M4: stale span published after gap flush must be dropped as silence")
        XCTAssertTrue(out.allSatisfy { $0 == 0 }, "M4: zero stale 1111 samples may be heard")
        XCTAssertEqual(cmic_playout_ring_span_used(ring.raw), 0, "M4: dropped stale span must be reclaimed")

        // Fresh post-gap audio (epoch dAfterGap) plays immediately!
        let fresh = [Int16](repeating: 2222, count: 480 * 2)
        XCTAssertTrue(fresh.withUnsafeBufferPointer {
            cmic_playout_ring_push(ring.raw, $0.baseAddress!, 480, 2, 1, nil, nil, 0, dAfterGap, t0 + 86_000_000, t0 + 86_000_000)
        })
        out = [Int16](repeating: 0, count: 256 * 2)
        let okFresh = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 90_000_000) }
        XCTAssertTrue(okFresh)
        XCTAssertEqual(out[0], 2222)
    }

    /// M4 deterministic test 2: stop producer IMMEDIATELY AFTER `write_pos` is published,
    /// verify both (A) post-gap flush suppresses stale PCM and (B) concurrent flush mid-copy is caught by post-copy epoch recheck.
    func testM4StopProducerImmediatelyAfterWritePosPublishSuppressesStaleAndRechecksEpochAfterCopy() {
        final class DualGate: @unchecked Sendable {
            let postEntered = DispatchSemaphore(value: 0), postRelease = DispatchSemaphore(value: 0)
            let copyEntered = DispatchSemaphore(value: 0), copyRelease = DispatchSemaphore(value: 0)
            let postFired = CMicAtomicBool(false), copyFired = CMicAtomicBool(false)
        }
        let ring = SendableRef(cmic_playout_ring_create(48_000, 2))
        defer { cmic_playout_ring_destroy(ring.raw) }
        cmic_playout_ring_set_stall_threshold_ns(ring.raw, 50_000_000) // 50 ms
        let t0: UInt64 = 20_000_000_000
        cmic_playout_ring_set_device_running(ring.raw, true, t0)
        cmic_playout_ring_sync_route(ring.raw, 1, nil, nil, 0, t0)

        var out = [Int16](repeating: 99, count: 256 * 2)
        _ = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 5_000_000) }

        // Part A: Producer pauses IMMEDIATELY AFTER write_pos is published; Core Audio gap + flush occurs before resume.
        let gateA = DualGate()
        let ptrA = Unmanaged.passRetained(gateA).toOpaque()
        defer {
            cmic_playout_ring_set_test_hooks(ring.raw, nil, nil, nil, nil)
            Unmanaged<DualGate>.fromOpaque(ptrA).release()
        }
        let postHook: cmic_playout_test_hook_t = { raw in
            guard let raw else { return }
            let g = Unmanaged<DualGate>.fromOpaque(raw).takeUnretainedValue()
            if !g.postFired.exchange(true) {
                g.postEntered.signal()
                _ = g.postRelease.wait(timeout: .now() + .seconds(15))
            }
        }
        let copyHook: cmic_playout_test_hook_t = { raw in
            guard let raw else { return }
            let g = Unmanaged<DualGate>.fromOpaque(raw).takeUnretainedValue()
            if !g.copyFired.exchange(true) {
                g.copyEntered.signal()
                _ = g.copyRelease.wait(timeout: .now() + .seconds(15))
            }
        }

        cmic_playout_ring_set_test_hooks(ring.raw, nil, postHook, nil, ptrA)
        let d0 = cmic_playout_ring_discontinuity_epoch(ring.raw)
        let prodA = Self.spawnJoinableThread {
            let stale = [Int16](repeating: 1111, count: 480 * 2)
            _ = stale.withUnsafeBufferPointer {
                cmic_playout_ring_push(ring.raw, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d0, t0 + 6_000_000, t0 + 6_000_000)
            }
        }
        XCTAssertEqual(gateA.postEntered.wait(timeout: .now() + .seconds(15)), .success)

        // Core Audio gap + flush occurs while producer is stopped immediately after write_pos publication!
        out = [Int16](repeating: 99, count: 256 * 2)
        let okGapA = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 80_000_000) }
        XCTAssertFalse(okGapA)
        XCTAssertTrue(out.allSatisfy { $0 == 0 }, "M4-after-publish: gap callback must flush stale 1111 to silence")
        gateA.postRelease.signal()
        pthread_join(prodA, nil)
        cmic_playout_ring_set_test_hooks(ring.raw, nil, nil, nil, nil)

        out = [Int16](repeating: 99, count: 256 * 2)
        let okPostA = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 85_000_000) }
        XCTAssertFalse(okPostA)
        XCTAssertTrue(out.allSatisfy { $0 == 0 }, "M4-after-publish: subsequent callback must hear zero stale 1111")

        // Part B: Producer pauses IMMEDIATELY AFTER write_pos is published; reader copies stale 1111, then flush happens before post-copy epoch recheck!
        let gateB = DualGate()
        let ptrB = Unmanaged.passRetained(gateB).toOpaque()
        defer {
            cmic_playout_ring_set_test_hooks(ring.raw, nil, nil, nil, nil)
            Unmanaged<DualGate>.fromOpaque(ptrB).release()
        }
        cmic_playout_ring_set_test_hooks(ring.raw, nil, postHook, copyHook, ptrB)
        let d1 = cmic_playout_ring_discontinuity_epoch(ring.raw)
        let prodB = Self.spawnJoinableThread {
            let stale = [Int16](repeating: 1111, count: 480 * 2)
            _ = stale.withUnsafeBufferPointer {
                cmic_playout_ring_push(ring.raw, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d1, t0 + 86_000_000, t0 + 86_000_000)
            }
        }
        XCTAssertEqual(gateB.postEntered.wait(timeout: .now() + .seconds(15)), .success)

        let readerOk = SendableRef(cmic_atomic_bool_create(true))
        let readerSawNonZero = SendableRef(cmic_atomic_bool_create(false))
        defer { cmic_atomic_bool_destroy(readerOk.raw); cmic_atomic_bool_destroy(readerSawNonZero.raw) }
        let reader = Self.spawnJoinableThread {
            var buf = [Int16](repeating: 99, count: 256 * 2)
            let ok = buf.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 90_000_000) }
            cmic_atomic_bool_store(readerOk.raw, ok)
            if buf.contains(where: { $0 != 0 }) { cmic_atomic_bool_store(readerSawNonZero.raw, true) }
        }
        XCTAssertEqual(gateB.copyEntered.wait(timeout: .now() + .seconds(15)), .success)

        // Flush advances discontinuity_epoch while reader has already copied 1111 and is about to run post-copy check!
        let d2 = cmic_playout_ring_flush(ring.raw)
        XCTAssertGreaterThan(d2, d1)
        gateB.copyRelease.signal()
        gateB.postRelease.signal()
        pthread_join(reader, nil)
        pthread_join(prodB, nil)
        cmic_playout_ring_set_test_hooks(ring.raw, nil, nil, nil, nil)

        XCTAssertFalse(cmic_atomic_bool_load(readerOk.raw), "M4-post-copy: concurrent flush must invalidate copied span")
        XCTAssertFalse(cmic_atomic_bool_load(readerSawNonZero.raw), "M4-post-copy: post-copy epoch recheck must zero output buffer")

        // Fresh audio in epoch d2 plays cleanly!
        let fresh = [Int16](repeating: 2222, count: 480 * 2)
        XCTAssertTrue(fresh.withUnsafeBufferPointer {
            cmic_playout_ring_push(ring.raw, $0.baseAddress!, 480, 2, 1, nil, nil, 0, d2, t0 + 92_000_000, t0 + 92_000_000)
        })
        out = [Int16](repeating: 0, count: 256 * 2)
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, t0 + 95_000_000) })
        XCTAssertEqual(out[0], 2222)
    }

    /// M3 C-ring rule test: missing host_time (0) in any overlapping chunk yields out_ht == 0 instead of fabricated time.
    func testM3CaptureRingPopReportsZeroHostTimeWhenAnyOverlappingChunkLacksValidTimestamp() {
        let ring = cmic_capture_ring_create(48_000, 1)
        defer { cmic_capture_ring_destroy(ring) }
        cmic_capture_ring_set_accepting(ring, true)
        let buf = [Int16](repeating: 77, count: 480)
        var out = [Int16](repeating: 0, count: 480)
        var sp: UInt64 = 0, ht: UInt64 = 999, ep: UInt64 = 0

        // Missing timestamp -> out_ht MUST be 0!
        buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 480, 48_000, 1, 0) }
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_capture_ring_pop(ring, $0.baseAddress!, 480, 1, &sp, &ht, &ep) })
        XCTAssertEqual(ht, 0, "M3: chunk without valid hostTime must report 0")

        // Mixed chunk (valid 240 + missing 240) -> out_ht MUST be 0!
        buf.withUnsafeBufferPointer {
            cmic_capture_ring_push(ring, $0.baseAddress!, 240, 48_000, 1, 50_000_000)
            cmic_capture_ring_push(ring, $0.baseAddress!, 240, 48_000, 1, 0)
        }
        XCTAssertTrue(out.withUnsafeMutableBufferPointer { cmic_capture_ring_pop(ring, $0.baseAddress!, 480, 1, &sp, &ht, &ep) })
        XCTAssertEqual(ht, 0, "M3: frame overlapping a missing-timestamp chunk must report 0")
    }

    func testPlayoutRingTaggedSamplesZeroCrossPeerOrPostRevokeLeakOnRealThreads() {
        let ring = SendableRef(cmic_playout_ring_create(48_000, 2))
        defer { cmic_playout_ring_destroy(ring.raw) }
        // Generous CA stall threshold so thread pauses during phase transitions don't flush active audio.
        cmic_playout_ring_set_stall_threshold_ns(ring.raw, 5_000_000_000)
        let startNs = cmic_monotonic_now_ns()
        cmic_playout_ring_set_device_running(ring.raw, true, startNs)

        let peerA: UInt64 = 1, peerB: UInt64 = 2
        let revokedA = SendableRef(cmic_atomic_bool_create(false)), revokedB = SendableRef(cmic_atomic_bool_create(false))
        let suspendA = SendableRef(cmic_atomic_u64_create(0)), suspendB = SendableRef(cmic_atomic_u64_create(0))
        defer { cmic_atomic_bool_destroy(revokedA.raw); cmic_atomic_bool_destroy(revokedB.raw); cmic_atomic_u64_destroy(suspendA.raw); cmic_atomic_u64_destroy(suspendB.raw) }

        let tagA: Int16 = 1111, tagB: Int16 = -2222
        let phase = SendableRef(cmic_atomic_i32_create(0))
        let wrongSampleCount = SendableRef(cmic_atomic_i64_create(0))
        let seenA = SendableRef(cmic_atomic_i64_create(0)), seenB = SendableRef(cmic_atomic_i64_create(0))
        let caPopCount = SendableRef(cmic_atomic_i64_create(0)), caSawIdle = SendableRef(cmic_atomic_bool_create(false))
        let workerPhaseAck = SendableRef(cmic_atomic_i32_create(-1))
        defer {
            cmic_atomic_i32_destroy(phase.raw); cmic_atomic_i64_destroy(wrongSampleCount.raw)
            cmic_atomic_i64_destroy(seenA.raw); cmic_atomic_i64_destroy(seenB.raw)
            cmic_atomic_i64_destroy(caPopCount.raw); cmic_atomic_bool_destroy(caSawIdle.raw)
            cmic_atomic_i32_destroy(workerPhaseAck.raw)
        }

        let workerThread = Self.spawnJoinableThread {
            let bufA = [Int16](repeating: tagA, count: 480 * 2)
            let bufB = [Int16](repeating: tagB, count: 480 * 2)
            var lastPhase: Int32 = -1
            while true {
                let p = cmic_atomic_i32_load(phase.raw)
                if p >= 5 { break }
                let now = cmic_monotonic_now_ns()
                if p != lastPhase {
                    cmic_playout_ring_flush(ring.raw)
                    switch p {
                    case 0, 3: cmic_playout_ring_sync_route(ring.raw, peerA, revokedA.raw, suspendA.raw, 0, now)
                    case 1: cmic_playout_ring_sync_route(ring.raw, peerB, revokedB.raw, suspendB.raw, 0, now)
                    default: cmic_playout_ring_sync_route(ring.raw, 0, nil, nil, 0, now)
                    }
                    lastPhase = p
                    cmic_atomic_i32_store(workerPhaseAck.raw, p)
                }
                let lw = cmic_playout_ring_low_water(ring.raw, now)
                if cmic_playout_ring_effective_available(ring.raw) < UInt64(lw) {
                    let disc = cmic_playout_ring_discontinuity_epoch(ring.raw)
                    if p == 0 || p == 3 || p == 4 {
                        bufA.withUnsafeBufferPointer { _ = cmic_playout_ring_push(ring.raw, $0.baseAddress!, 480, 2, peerA, revokedA.raw, suspendA.raw, 0, disc, now, now) }
                    } else if p == 1 {
                        bufB.withUnsafeBufferPointer { _ = cmic_playout_ring_push(ring.raw, $0.baseAddress!, 480, 2, peerB, revokedB.raw, suspendB.raw, 0, disc, now, now) }
                    }
                }
                cmic_playout_ring_wait(ring.raw, p == 0 || p == 1 || p == 3, lw, 2_000_000)
            }
        }

        let caThread = Self.spawnJoinableThread {
            var out = [Int16](repeating: 0, count: 256 * 2)
            while cmic_atomic_i32_load(phase.raw) < 5 {
                let pBefore = cmic_atomic_i32_load(phase.raw)
                let routeBefore = cmic_playout_ring_active_route(ring.raw)
                let now = cmic_monotonic_now_ns()
                let hasAudio = out.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring.raw, $0.baseAddress!, 256, 48_000, 2, now) }
                let routeAfter = cmic_playout_ring_active_route(ring.raw)
                let pAfter = cmic_atomic_i32_load(phase.raw)
                if pBefore == 2 && pAfter == 2 && !hasAudio && routeBefore == 0 && routeAfter == 0 {
                    cmic_atomic_bool_store(caSawIdle.raw, true)
                }
                if hasAudio {
                    var nonZeroVal: Int16 = 0
                    for s in out where s != 0 {
                        if nonZeroVal == 0 { nonZeroVal = s } else if s != nonZeroVal { _ = cmic_atomic_i64_add_fetch(wrongSampleCount.raw, 1) }
                    }
                    if nonZeroVal == tagA {
                        _ = cmic_atomic_i64_add_fetch(seenA.raw, 1)
                        if pBefore == pAfter && routeBefore != peerA && routeAfter != peerA {
                            _ = cmic_atomic_i64_add_fetch(wrongSampleCount.raw, 1)
                        }
                    } else if nonZeroVal == tagB {
                        _ = cmic_atomic_i64_add_fetch(seenB.raw, 1)
                        if pBefore == pAfter && routeBefore != peerB && routeAfter != peerB {
                            _ = cmic_atomic_i64_add_fetch(wrongSampleCount.raw, 1)
                        }
                    } else if nonZeroVal != 0 {
                        _ = cmic_atomic_i64_add_fetch(wrongSampleCount.raw, 1)
                    }
                }
                _ = cmic_atomic_i64_add_fetch(caPopCount.raw, 1)
                usleep(500)
            }
        }

        // Wait deterministically for each phase to produce observed audio/idle state instead of fixed 40 ms sleeps.
        XCTAssertTrue(waitForCondition { cmic_atomic_i64_load(seenA.raw) >= 5 })
        cmic_atomic_i32_store(phase.raw, 1); cmic_playout_ring_notify_mailbox(ring.raw)
        XCTAssertTrue(waitForCondition { cmic_atomic_i64_load(seenB.raw) >= 5 })
        cmic_atomic_i32_store(phase.raw, 2); cmic_playout_ring_notify_mailbox(ring.raw)
        XCTAssertTrue(waitForCondition { cmic_atomic_bool_load(caSawIdle.raw) })
        let seenABeforePhase3 = cmic_atomic_i64_load(seenA.raw)
        cmic_atomic_i32_store(phase.raw, 3); cmic_playout_ring_notify_mailbox(ring.raw)
        XCTAssertTrue(waitForCondition { cmic_atomic_i64_load(seenA.raw) >= seenABeforePhase3 + 5 })

        // External atomic revoke + suspend (fail closed immediately without writing active_route_id!)
        cmic_atomic_bool_store(revokedA.raw, true)
        cmic_playout_ring_suspend(ring.raw, peerA)
        cmic_atomic_i32_store(phase.raw, 4); cmic_playout_ring_notify_mailbox(ring.raw)
        // Wait for any pre-revoke in-flight pop to finish and worker to process phase 4, then sample baseline.
        let popsAtRevoke = cmic_atomic_i64_load(caPopCount.raw)
        XCTAssertTrue(waitForCondition {
            cmic_atomic_i32_load(workerPhaseAck.raw) >= 4 && cmic_atomic_i64_load(caPopCount.raw) >= popsAtRevoke + 2
        })
        let seenABeforeCheck = cmic_atomic_i64_load(seenA.raw)
        let popsBeforeCheck = cmic_atomic_i64_load(caPopCount.raw)
        XCTAssertTrue(waitForCondition { cmic_atomic_i64_load(caPopCount.raw) >= popsBeforeCheck + 25 })
        XCTAssertEqual(seenABeforeCheck, cmic_atomic_i64_load(seenA.raw), "Revoked peer A delivered samples after atomic suspend!")

        cmic_atomic_i32_store(phase.raw, 5); cmic_playout_ring_notify_mailbox(ring.raw)
        pthread_join(workerThread, nil); pthread_join(caThread, nil)

        XCTAssertEqual(cmic_atomic_i64_load(wrongSampleCount.raw), 0)
        XCTAssertGreaterThan(cmic_atomic_i64_load(seenA.raw), 0)
        XCTAssertGreaterThan(cmic_atomic_i64_load(seenB.raw), 0)
        XCTAssertEqual(cmic_playout_ring_signal_errors(ring.raw), 0)
    }

    func testPlayoutRingConstantLowWaterTracksMaxRecentRequestAndAgesOut() {
        let ring = cmic_playout_ring_create(48_000, 2)
        defer { cmic_playout_ring_destroy(ring) }
        let t0: UInt64 = 10_000_000_000
        cmic_playout_ring_set_device_running(ring, true, t0)
        var out = [Int16](repeating: 0, count: 1024 * 2)

        XCTAssertEqual(cmic_playout_ring_low_water(ring, t0), 256)
        out.withUnsafeMutableBufferPointer { _ = cmic_playout_ring_pop(ring, $0.baseAddress!, 128, 48_000, 2, t0) }
        XCTAssertEqual(cmic_playout_ring_low_water(ring, t0), 256)
        out.withUnsafeMutableBufferPointer { _ = cmic_playout_ring_pop(ring, $0.baseAddress!, 512, 48_000, 2, t0 + 100_000_000) }
        XCTAssertEqual(cmic_playout_ring_low_water(ring, t0 + 100_000_000), 512)
        out.withUnsafeMutableBufferPointer { _ = cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 2_000_000_000) }
        XCTAssertEqual(cmic_playout_ring_low_water(ring, t0 + 2_000_000_000), 512)
        out.withUnsafeMutableBufferPointer { _ = cmic_playout_ring_pop(ring, $0.baseAddress!, 256, 48_000, 2, t0 + 4_200_000_000) }
        XCTAssertEqual(cmic_playout_ring_low_water(ring, t0 + 4_200_000_000), 256)
    }

    func testRealtimePolicyRequestAndSimulatedRefusalFallback() {
        let granted = SendableRef(cmic_atomic_bool_create(false)), refused = SendableRef(cmic_atomic_bool_create(false))
        defer { cmic_atomic_bool_destroy(granted.raw); cmic_atomic_bool_destroy(refused.raw) }
        let t1 = Self.spawnJoinableThread { var kr: kern_return_t = 0; let ok = cmic_set_realtime_thread_policy(10, 2, 5, false, &kr); cmic_atomic_bool_store(granted.raw, ok || kr != KERN_SUCCESS) }
        let t2 = Self.spawnJoinableThread { var kr: kern_return_t = 0; let ok = cmic_set_realtime_thread_policy(10, 2, 5, true, &kr); cmic_atomic_bool_store(refused.raw, !ok && kr != KERN_SUCCESS) }
        pthread_join(t1, nil); pthread_join(t2, nil)
        XCTAssertTrue(cmic_atomic_bool_load(granted.raw))
        XCTAssertTrue(cmic_atomic_bool_load(refused.raw))
    }

    func testRingHotPathZeroHeapAllocations() {
        let capRing = cmic_capture_ring_create(48_000, 1), playRing = cmic_playout_ring_create(48_000, 2)
        defer { cmic_capture_ring_destroy(capRing); cmic_playout_ring_destroy(playRing) }
        let t0: UInt64 = 1_000_000_000
        cmic_capture_ring_set_accepting(capRing, true)
        cmic_playout_ring_set_device_running(playRing, true, t0)
        cmic_playout_ring_sync_route(playRing, 1, nil, nil, 0, t0)

        let capIn = [Int16](repeating: 42, count: 256), playIn = [Int16](repeating: 99, count: 480 * 2)
        var capOut = [Int16](repeating: 0, count: 480), playOut = [Int16](repeating: 0, count: 256 * 2)
        var sp: UInt64 = 0, ht: UInt64 = 0, ep: UInt64 = 0

        capIn.withUnsafeBufferPointer { cmic_capture_ring_push(capRing, $0.baseAddress!, 256, 48_000, 1, t0); cmic_capture_ring_push(capRing, $0.baseAddress!, 256, 48_000, 1, t0 + 1000) }
        _ = capOut.withUnsafeMutableBufferPointer { cmic_capture_ring_pop(capRing, $0.baseAddress!, 480, 1, &sp, &ht, &ep) }
        _ = playIn.withUnsafeBufferPointer { cmic_playout_ring_push(playRing, $0.baseAddress!, 480, 2, 1, nil, nil, 0, cmic_playout_ring_discontinuity_epoch(playRing), t0, t0) }
        _ = playOut.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(playRing, $0.baseAddress!, 256, 48_000, 2, t0 + 5_000_000) }

        var before = malloc_statistics_t(), after = malloc_statistics_t()
        let zone = malloc_default_zone()
        malloc_zone_statistics(zone, &before)
        capIn.withUnsafeBufferPointer { cin in
            capOut.withUnsafeMutableBufferPointer { cout in
                playIn.withUnsafeBufferPointer { pin in
                    playOut.withUnsafeMutableBufferPointer { pout in
                        let disc = cmic_playout_ring_discontinuity_epoch(playRing)
                        for i in 0..<2_000 {
                            let ts = t0 + UInt64(i + 2) * 5_333_333
                            cmic_capture_ring_push(capRing, cin.baseAddress!, 256, 48_000, 1, ts)
                            cmic_capture_ring_push(capRing, cin.baseAddress!, 256, 48_000, 1, ts + 2_666_666)
                            _ = cmic_capture_ring_pop(capRing, cout.baseAddress!, 480, 1, &sp, &ht, &ep)
                            _ = cmic_playout_ring_push(playRing, pin.baseAddress!, 480, 2, 1, nil, nil, 0, disc, ts, ts)
                            _ = cmic_playout_ring_pop(playRing, pout.baseAddress!, 256, 48_000, 2, ts)
                        }
                    }
                }
            }
        }
        malloc_zone_statistics(zone, &after)
        XCTAssertEqual(after.blocks_in_use, before.blocks_in_use, "RT ring hot path must allocate zero heap blocks")
    }

    /// asserts BOTH lower and upper bounds on no-signal bounded sleep,
    /// and asserts EACH coordinated wake-up round independently so even one lost wake-up fails!
    func testWakeupProtocolImmediateSignalAndBoundedSleep() {
        let capRing = cmic_capture_ring_create(48_000, 1), playRing = cmic_playout_ring_create(48_000, 2)
        defer { cmic_capture_ring_destroy(capRing); cmic_playout_ring_destroy(playRing) }

        // 1. No-signal bounded sleep must wait near its 25 ms bound (neither immediate return nor 5 s clamp/hang!).
        // Real-time sleep upper bound: strict 150 ms locally; widened to 2,000 ms under SKYMIC_SLOW_MACHINE=1
        // because shared CI runners preempt threads >150 ms (still well below CMIC_MAX_WAIT_NS = 5,000 ms).
        let sleepUpperLimitMs = isSlowMachine ? 2_000.0 : 150.0
        let t0 = cmic_monotonic_now_ns()
        cmic_capture_ring_wait(capRing, 480, 25_000_000)
        let capSleepMs = Double(cmic_monotonic_now_ns() - t0) / 1_000_000.0
        XCTAssertGreaterThanOrEqual(capSleepMs, 18.0, "no-signal capture sleep returned early (\(capSleepMs) ms)")
        XCTAssertLessThan(capSleepMs, sleepUpperLimitMs, "no-signal capture sleep exceeded bound (\(capSleepMs) ms)")

        let t1 = cmic_monotonic_now_ns()
        cmic_playout_ring_wait(playRing, false, 256, 25_000_000)
        let playSleepMs = Double(cmic_monotonic_now_ns() - t1) / 1_000_000.0
        XCTAssertGreaterThanOrEqual(playSleepMs, 18.0, "no-signal playout sleep returned early (\(playSleepMs) ms)")
        XCTAssertLessThan(playSleepMs, sleepUpperLimitMs, "no-signal playout sleep exceeded bound (\(playSleepMs) ms)")

        // 2. Per-round independent wake-up check: timeout = 2,000 ms, signal fires after 500 us ->
        //    even ONE lost wake-up blocks for the full 2,000 ms and FAILS, while normal wakeups
        //    tolerate 100 ms+ scheduling pauses without flaking!
        let wakeUpperLimitMs = isSlowMachine ? 1_500.0 : 500.0
        let capRef = SendableRef(capRing), playRef = SendableRef(playRing)
        for round in 0..<25 {
            _ = cmic_capture_ring_clear_mailbox_pending(capRing)
            let done1 = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async {
                usleep(500)
                cmic_capture_ring_notify_mailbox(capRef.raw)
                done1.signal()
            }
            let rStart1 = cmic_monotonic_now_ns()
            cmic_capture_ring_wait(capRing, 0, 2_000_000_000)
            let wakeMs1 = Double(cmic_monotonic_now_ns() - rStart1) / 1_000_000.0
            _ = done1.wait(timeout: .now() + .seconds(15))
            XCTAssertLessThan(wakeMs1, wakeUpperLimitMs, "capture round \(round) lost wake-up (took \(wakeMs1) ms vs 2000 ms timeout)")

            _ = cmic_playout_ring_clear_mailbox_pending(playRing)
            let done2 = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async {
                usleep(500)
                cmic_playout_ring_notify_mailbox(playRef.raw)
                done2.signal()
            }
            let rStart2 = cmic_monotonic_now_ns()
            cmic_playout_ring_wait(playRing, false, 256, 2_000_000_000)
            let wakeMs2 = Double(cmic_monotonic_now_ns() - rStart2) / 1_000_000.0
            _ = done2.wait(timeout: .now() + .seconds(15))
            XCTAssertLessThan(wakeMs2, wakeUpperLimitMs, "playout round \(round) lost wake-up (took \(wakeMs2) ms vs 2000 ms timeout)")
        }
    }
}
