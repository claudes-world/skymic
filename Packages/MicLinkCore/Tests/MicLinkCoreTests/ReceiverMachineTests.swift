// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class ReceiverMachineTests: XCTestCase {
    // MARK: - Helpers

    private func makeBootedReceiver(startMs: UInt64 = 1_000) -> MachineDriver<ReceiverMachine> {
        var driver = MachineDriver(ReceiverMachine(), startMs: startMs)
        driver.sendRaw(.credential(active: TestFixtures.revision1), at: startMs)
        let bootEffects = driver.sendRaw(.boot(Timing.defaultPort), at: startMs)
        let token = driver.machine.state.listenerToken
        XCTAssertTrue(bootEffects.contains(.listen(token: token, port: Timing.defaultPort)))
        driver.sendRaw(
            .listener(
                token: token,
                .listening(
                    address: TestFixtures.receiverBoundary.localAddress,
                    index: TestFixtures.receiverBoundary.localInterfaceIndex,
                    port: Timing.defaultPort
                ),
                invalidLinks: []
            ),
            at: startMs + 10
        )
        return driver
    }

    /// Drives an offer through answer commit -> output running -> verified + ctl -> running snapshot -> packet 1 -> active A routed.
    private func makeReceivingReceiver(
        startMs: UInt64 = 1_000
    ) -> (driver: MachineDriver<ReceiverMachine>, epoch: UInt64, linkID: UUID) {
        var driver = makeBootedReceiver(startMs: startMs)
        let epoch = driver.machine.state.epoch
        let linkID = driver.uuids.next()
        let ticket = driver.uuids.next()
        let session = driver.uuids.next()

        driver.sendRaw(
            .offer(
                id: linkID,
                ticket: ticket,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: session,
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: startMs + 20
        )
        driver.sendRaw(.link(epoch: epoch, id: linkID, .created(.success(()))), at: startMs + 30)
        driver.sendRaw(
            .link(epoch: epoch, id: linkID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
            at: startMs + 40
        )
        let outToken = driver.machine.state.outputToken
        driver.sendRaw(.replied(id: linkID, ticket: ticket, .success(())), at: startMs + 45)
        driver.sendRaw(.output(token: outToken, .running), at: startMs + 50)
        driver.sendRaw(
            .link(epoch: epoch, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
            at: startMs + 60
        )
        driver.sendRaw(.link(epoch: epoch, id: linkID, .channelOpen), at: startMs + 70)
        driver.sendRaw(
            .link(epoch: epoch, id: linkID, .control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0))),
            at: startMs + 80
        )
        driver.sendRaw(.link(epoch: epoch, id: linkID, .packets(1)), at: startMs + 90)

        XCTAssertEqual(driver.machine.state.active?.id, linkID)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(driver.machine.routedLinkID, linkID)
        XCTAssertNil(driver.machine.state.staged)
        return (driver, epoch, linkID)
    }

    /// Admits and commits a staged B link, verifies it, and opens ctl.
    private func stageVerifiedB(
        in driver: inout MachineDriver<ReceiverMachine>,
        baseMs: UInt64
    ) -> UUID {
        let epoch = driver.machine.state.epoch
        let bID = driver.uuids.next()
        let ticket = driver.uuids.next()
        let session = driver.uuids.next()
        driver.sendRaw(
            .offer(
                id: bID,
                ticket: ticket,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: session,
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: baseMs
        )
        driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: baseMs + 10)
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
            at: baseMs + 20
        )
        driver.sendRaw(.replied(id: bID, ticket: ticket, .success(())), at: baseMs + 25)
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
            at: baseMs + 30
        )
        driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: baseMs + 40)
        return bID
    }

    // MARK: - Rows 1 & 2: Boot, Listener, Recheck, Live Failure vs Failed Refresh

    func testRows1And2_ListenerLifecycleFailedRefreshVsLiveFailureAndSocketOnlyFailure() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        let recheckAlarm = driver.machine.state.alarm(kind: .recheck, link: nil)!
        XCTAssertEqual(recheckAlarm.dueMs, 1_000 + Timing.receiverRecheckIntervalMs)

        // Path change immediately invalidates verification, detaches route, clears selection,
        // replaces older listener token, and rearms 30 s recheck.
        let oldToken = driver.machine.state.listenerToken
        let pathEffects = driver.sendRaw(.pathChanged, at: 2_000)
        let newToken = driver.machine.state.listenerToken
        XCTAssertEqual(newToken, oldToken + 1)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertNil(driver.machine.state.active?.selected)
        XCTAssertEqual(pathEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertTrue(pathEffects.contains(.listen(token: newToken, port: Timing.defaultPort)))
        XCTAssertEqual(pathEffects.armedAlarms(kind: .recheck).first?.dueMs, 2_000 + Timing.receiverRecheckIntervalMs)

        // Fresh transport + advancing RTP restores routing on A cleanly.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
            at: 2_005
        )
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: 2_008)
        XCTAssertEqual(driver.machine.routedLinkID, aID)

        // Stale listener result with oldToken is ignored.
        XCTAssertTrue(driver.sendRaw(.listener(token: oldToken, .unavailable("stale"), invalidLinks: [aID]), at: 2_010).isEmpty)
        XCTAssertEqual(driver.machine.state.active?.id, aID)

        // Socket-only failure (.portInUse, invalidLinks: []) leaves valid media A alone AND does NOT tight-loop!
        let portFailEffects = driver.sendRaw(.listener(token: newToken, .portInUse(Timing.defaultPort), invalidLinks: []), at: 2_020)
        XCTAssertTrue(portFailEffects.isEmpty)
        XCTAssertEqual(driver.machine.state.active?.id, aID)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertNotNil(driver.machine.state.alarm(kind: .recheck, link: nil))

        // listenerFailed while NOT listening does not trigger immediate refresh.
        XCTAssertTrue(driver.sendRaw(.listenerFailed(newToken), at: 2_030).isEmpty)

        // Recheck expiry refreshes listener.
        let recheck2 = driver.machine.state.alarm(kind: .recheck, link: nil)!
        let recheckEffects = driver.sendRaw(.fired(epoch: epoch, recheck2), at: recheck2.dueMs)
        let liveToken = driver.machine.state.listenerToken
        XCTAssertTrue(recheckEffects.contains(.listen(token: liveToken, port: Timing.defaultPort)))
        driver.sendRaw(
            .listener(
                token: liveToken,
                .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: Timing.defaultPort),
                invalidLinks: []
            ),
            at: recheck2.dueMs + 10
        )

        // Subsequent live listener failure DOES request an immediate refresh!
        let liveFailEffects = driver.sendRaw(.listenerFailed(liveToken), at: recheck2.dueMs + 100)
        XCTAssertEqual(driver.machine.state.listenerToken, liveToken + 1)
        XCTAssertTrue(liveFailEffects.contains(.listen(token: liveToken + 1, port: Timing.defaultPort)))

        // Listener result reporting boundary disappearance (invalidLinks: [aID]) closes A!
        let invalidEffects = driver.sendRaw(
            .listener(token: liveToken + 1, .unavailable("tailscale down"), invalidLinks: [aID]),
            at: recheck2.dueMs + 120
        )
        XCTAssertNil(driver.machine.state.active)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(invalidEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertTrue(invalidEffects.linkEffects(for: aID).contains { $0.effect == .close })
    }

    // MARK: - Row 3: Pairing & Credential Changes

    func testRow3_CredentialRevocationClosesActiveRefusesAnsweringAndPreservesOnUnrelatedPendingExpiry() {
        var (driver, _, aID) = makeReceivingReceiver(startMs: 1_000)

        driver.sendRaw(.pairing(true), at: 1_200)
        XCTAssertTrue(driver.machine.state.pairing)

        // Pending expiry leaves active revision unchanged -> A stays alive!
        let noopEffects = driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_250)
        XCTAssertTrue(noopEffects.isEmpty)
        XCTAssertEqual(driver.machine.state.active?.id, aID)

        // Admit B in .answering.
        let bID = driver.uuids.next()
        let ticket = driver.uuids.next()
        let session = driver.uuids.next()
        driver.sendRaw(
            .offer(
                id: bID,
                ticket: ticket,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: session,
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: 1_300
        )

        // Credential removed mid-negotiation -> closes A with bye("revoked"), refuses B's ticket with .notRecognised!
        let revEffects = driver.sendRaw(.credential(active: nil), at: 1_350)
        XCTAssertNil(driver.machine.state.active)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(revEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertTrue(revEffects.sentControls(for: aID).contains {
            if case .bye(_, reason: "revoked") = $0 { return true }
            return false
        })
        XCTAssertEqual(revEffects.replies(), [ReplyRecord(id: bID, ticket: ticket, reply: .notRecognised)])
        // Output stop armed for 5 s since last committed link was lost.
        XCTAssertEqual(revEffects.armedAlarms(kind: .outputStop).first?.dueMs, 1_350 + Timing.receiverOutputStopDelayMs)
    }

    // MARK: - Rows 4, 5, 6, 7, 8: Offer Admission, Answer Creation, Failures, Commit & Replied

    func testRows4To8_AdmissionChecksAndAnswerReadyRechecks() {
        var driver = makeBootedReceiver(startMs: 1_000)
        let epoch = driver.machine.state.epoch

        // Stale credential -> plain 1 (.notRecognised).
        let t1 = driver.uuids.next()
        let id1 = driver.uuids.next()
        let badCred = driver.sendRaw(
            .offer(id: id1, ticket: t1, peer: TestFixtures.peerID, revision: TestFixtures.revision2, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_020
        )
        XCTAssertEqual(badCred.replies(), [ReplyRecord(id: id1, ticket: t1, reply: .notRecognised)])

        // Boundary mismatch with listener -> unavailable (.close).
        let t2 = driver.uuids.next()
        let id2 = driver.uuids.next()
        let badBoundary = driver.sendRaw(
            .offer(id: id2, ticket: t2, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: LinkBoundary(local: "100.64.0.99", remote: "100.64.0.1", index: 9), sdp: TestFixtures.offerSDP),
            at: 1_030
        )
        XCTAssertEqual(badBoundary.replies(), [ReplyRecord(id: id2, ticket: t2, reply: .close)])

        // Empty SDP -> signed 8 (.internalError).
        let t3 = driver.uuids.next()
        let id3 = driver.uuids.next()
        let badSDP = driver.sendRaw(
            .offer(id: id3, ticket: t3, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: Data()),
            at: 1_040
        )
        XCTAssertEqual(badSDP.replies(), [ReplyRecord(id: id3, ticket: t3, reply: .internalError)])

        // Valid Offer -> admits B, arms 2000 ms answer deadline, emits .create (does NOT start output yet!).
        let bID = driver.uuids.next()
        let ticket = driver.uuids.next()
        let session = driver.uuids.next()
        let admitEffects = driver.sendRaw(
            .offer(id: bID, ticket: ticket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: session, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_050
        )
        XCTAssertEqual(driver.machine.state.staged?.phase, .answering)
        XCTAssertFalse(driver.machine.state.staged!.committed)
        XCTAssertEqual(driver.machine.state.output, .stopped) // Answering B does NOT start output!
        XCTAssertEqual(admitEffects.armedAlarms(kind: .answer).first?.dueMs, 1_050 + Timing.receiverAnswerTimeoutMs)
        XCTAssertTrue(admitEffects.linkEffects(for: bID).contains { $0.effect == .create(TestFixtures.receiverBoundary) })

        // Occupied B: another peer or duplicate session still gets signed 4 (.busy).
        let tBusyOther = driver.uuids.next()
        let idBusyOther = driver.uuids.next()
        let busyOtherEffects = driver.sendRaw(
            .offer(id: idBusyOther, ticket: tBusyOther, peer: TestFixtures.otherPeerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_060
        )
        XCTAssertEqual(busyOtherEffects.replies(), [ReplyRecord(id: idBusyOther, ticket: tBusyOther, reply: .busy)])

        let tBusyDupSession = driver.uuids.next()
        let idBusyDupSession = driver.uuids.next()
        let busyDupSessionEffects = driver.sendRaw(
            .offer(id: idBusyDupSession, ticket: tBusyDupSession, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: session, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_061
        )
        XCTAssertEqual(busyDupSessionEffects.replies(), [ReplyRecord(id: idBusyDupSession, ticket: tBusyDupSession, reply: .busy)])

        // Created succeeds -> emits .answer(ticket:revision:offer:).
        let createdEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_070)
        XCTAssertTrue(createdEffects.linkEffects(for: bID).contains {
            $0.effect == .answer(ticket: ticket, revision: TestFixtures.revision1, offer: TestFixtures.offerSDP)
        })

        // Nil revision at answerReady fails closed (.notRecognised) and disposes B without starting output!
        let nilRevEffects = driver.sendRaw(
            .link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: nil, .success(TestFixtures.answerSDP))),
            at: 1_080
        )
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.output, .stopped)
        XCTAssertEqual(nilRevEffects.replies(), [ReplyRecord(id: bID, ticket: ticket, reply: .notRecognised)])
        XCTAssertTrue(nilRevEffects.linkEffects(for: bID).contains { $0.effect == .close })

        // Answer failure (.noCandidate -> signed 7) & answer timeout (signed 8) & client cancellation (.close).
        let b2 = driver.uuids.next()
        let tB2 = driver.uuids.next()
        driver.sendRaw(.offer(id: b2, ticket: tB2, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 1_100)
        driver.sendRaw(.link(epoch: epoch, id: b2, .created(.success(()))), at: 1_110)
        let noCand = driver.sendRaw(.link(epoch: epoch, id: b2, .answerReady(ticket: tB2, revision: TestFixtures.revision1, .failure(.noCandidate))), at: 1_120)
        XCTAssertEqual(noCand.replies(), [ReplyRecord(id: b2, ticket: tB2, reply: .noCandidate)])

        let b3 = driver.uuids.next()
        let tB3 = driver.uuids.next()
        driver.sendRaw(.offer(id: b3, ticket: tB3, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 1_200)
        let ansAlarm = driver.machine.state.alarm(kind: .answer, link: b3)!
        let ansTimeout = driver.sendRaw(.fired(epoch: epoch, ansAlarm), at: ansAlarm.dueMs)
        XCTAssertEqual(ansTimeout.replies(), [ReplyRecord(id: b3, ticket: tB3, reply: .internalError)])

        let b4 = driver.uuids.next()
        let tB4 = driver.uuids.next()
        driver.sendRaw(.offer(id: b4, ticket: tB4, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 4_000)
        let cancelEffects = driver.sendRaw(.cancelled(id: b4, ticket: tB4), at: 4_050)
        XCTAssertEqual(cancelEffects.replies(), [ReplyRecord(id: b4, ticket: tB4, reply: .close)])
        XCTAssertNil(driver.machine.state.staged)

        // Failed Answer write removes committed B and invalidates pending output open!
        let b5 = driver.uuids.next()
        let tB5 = driver.uuids.next()
        driver.sendRaw(.offer(id: b5, ticket: tB5, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 5_000)
        driver.sendRaw(.link(epoch: epoch, id: b5, .created(.success(()))), at: 5_010)
        let commitEffects = driver.sendRaw(.link(epoch: epoch, id: b5, .answerReady(ticket: tB5, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))), at: 5_020)
        XCTAssertEqual(commitEffects.replies(), [ReplyRecord(id: b5, ticket: tB5, reply: .answer(TestFixtures.answerSDP))])
        XCTAssertEqual(driver.machine.state.output, .starting)
        let pendingOutToken = driver.machine.state.outputToken

        let writeFailEffects = driver.sendRaw(.replied(id: b5, ticket: tB5, .failure(.timeout)), at: 5_030)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.output, .stopped)
        XCTAssertGreaterThan(driver.machine.state.outputToken, pendingOutToken)
        XCTAssertTrue(writeFailEffects.contains(.output(token: driver.machine.state.outputToken, run: false)))

        // Stale output completion for pendingOutToken CANNOT restart stopped device!
        XCTAssertTrue(driver.sendRaw(.output(token: pendingOutToken, .running), at: 5_040).isEmpty)
        XCTAssertEqual(driver.machine.state.output, .stopped)
    }

    // MARK: - Rows 9, 10, 11, 12: Verification, Snapshots, RTP, Races (Both Winners + Stale Ack)

    func testRows9To12_NeverRoutesBeforeVerificationAndRaceBothWinners() {
        // Never audio/routing before verification!
        do {
            var driver = makeBootedReceiver(startMs: 1_000)
            let epoch = driver.machine.state.epoch
            let bID = driver.uuids.next()
            let ticket = driver.uuids.next()
            driver.sendRaw(.offer(id: bID, ticket: ticket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 1_020)
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
            driver.sendRaw(.link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))), at: 1_040)
            driver.sendRaw(.output(token: driver.machine.state.outputToken, .running), at: 1_045)
            driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 1_050)
            driver.sendRaw(.link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0))), at: 1_060)

            // Packets arrive while NOT yet verified -> updates baseline only, NEVER routes!
            let preVerifyPackets = driver.sendRaw(.link(epoch: epoch, id: bID, .packets(10)), at: 1_070)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertTrue(preVerifyPackets.routes().isEmpty)
            XCTAssertEqual(driver.machine.state.staged?.baseline, 10)

            // Now verified -> starts monitoring, arms health/sender/audio, STILL not routed until packets > 10!
            driver.sendRaw(.link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)), at: 1_080)
            XCTAssertNil(driver.machine.routedLinkID)

            // Packet 11 arrives after verification -> routes B and promotes to A!
            let winEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .packets(11)), at: 1_090)
            XCTAssertEqual(driver.machine.routedLinkID, bID)
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(winEffects.routes(), [RouteChange(from: nil, to: bID)])
        }

        // Race winner = B: atomic route(from: A, to: B) before selected health on B, closes prior A!
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 1_200)
            driver.sendRaw(.link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0))), at: 1_250)

            let bWinEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .packets(1)), at: 1_260)
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertEqual(driver.machine.routedLinkID, bID)
            XCTAssertEqual(bWinEffects.routes(), [RouteChange(from: aID, to: bID)])
            XCTAssertTrue(bWinEffects.linkEffects(for: aID).contains { $0.effect == .close })

            // Route must precede selected health on B!
            let routeIdx = bWinEffects.firstIndex { if case .route(from: aID, to: bID) = $0 { return true }; return false }!
            let healthIdx = bWinEffects.firstIndex {
                if case let .link(_, id, .send(.health(_, _, _, selected, _))) = $0, id == bID, selected { return true }
                return false
            }!
            XCTAssertLessThan(routeIdx, healthIdx)
        }

        // Race winner = A with live return path (ack <= 1500 ms) discards B including unfinished ticket!
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let bID = driver.uuids.next()
            let ticket = driver.uuids.next()
            driver.sendRaw(.offer(id: bID, ticket: ticket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 1_200)
            XCTAssertEqual(driver.machine.state.staged?.phase, .answering)

            // A receives advancing audio while ack=1 (sent at 1070, age 150 <= 1500) -> A wins, discards unfinished B!
            let aWinEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: 1_220)
            XCTAssertEqual(driver.machine.state.active?.id, aID)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertEqual(driver.machine.routedLinkID, aID)
            XCTAssertEqual(aWinEffects.replies(), [ReplyRecord(id: bID, ticket: ticket, reply: .close)])
            XCTAssertTrue(aWinEffects.linkEffects(for: bID).contains { $0.effect == .close })
        }

        // Race with STALE ack on A (> 1500 ms): A keeps local playout AND does NOT discard B!
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            // Keep A's snapshot current at t=2700, STILL echoing old health seq=1 sent at t=1070 (age 1630 > 1500)!
            driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))), at: 2_700)
            let bID = stageVerifiedB(in: &driver, baseMs: 2_750)

            let staleAckAudio = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(5)), at: 2_800)
            XCTAssertEqual(driver.machine.state.active?.id, aID)
            XCTAssertEqual(driver.machine.routedLinkID, aID) // Continues local playout!
            XCTAssertEqual(driver.machine.state.staged?.id, bID) // Does NOT discard B!
            XCTAssertTrue(staleAckAudio.linkEffects(for: bID).isEmpty)
        }
    }

    // MARK: - Row 13: Paused B Selection, Waiting, and Reevaluation on A Removal

    func testRow13_PausedSelectionWaitingAndReevaluationOnARemoval() {
        // Case 1: No A -> paused B is selected immediately with silent playout!
        do {
            var driver = makeBootedReceiver(startMs: 1_000)
            let epoch = driver.machine.state.epoch
            let bID = stageVerifiedB(in: &driver, baseMs: 1_050)
            driver.sendRaw(.output(token: driver.machine.state.outputToken, .running), at: 1_095)

            let pauseEffects = driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: 1_100
            )
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertTrue(pauseEffects.cancelledAlarms(kind: .verify).count == 1)
            XCTAssertTrue(pauseEffects.sentControls(for: bID).contains {
                if case .health(_, _, _, selected: true, output: true) = $0 { return true }
                return false
            })
        }

        // Case 2: A exists -> paused B waits (no replacement on silence alone), then promotes on A removal!
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 1_200)

            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: 1_260
            )
            XCTAssertEqual(driver.machine.state.active?.id, aID)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.phase, .paused)

            // Now A closes -> paused B is reevaluated and promoted!
            let closeAEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .closed(.timeout)), at: 1_300)
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertEqual(closeAEffects.routes(), [RouteChange(from: aID, to: nil)])
            XCTAssertTrue(closeAEffects.sentControls(for: bID).contains {
                if case .health(_, _, _, selected: true, output: true) = $0 { return true }
                return false
            })
        }
    }

    // MARK: - Rows 10, 14, 15, 16: Repeated Running, Stall, Drop, Control Stall Recovery & Health Cadence

    func testRows10And14To16_RepeatedRunningDoesNotExtendAudioAndPostBlackoutAudioRecoversWithoutSnapshot() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // Repeated running snapshot does NOT extend audio deadline!
        let audioBefore = driver.machine.state.alarm(kind: .audio, link: aID)!
        XCTAssertEqual(audioBefore.dueMs, 1_090 + Timing.receiverAudioDeadlineMs)
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))),
            at: 1_500
        )
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioBefore)

        // Audio deadline expires -> A becomes stalled, silences route, clears selection, arms drop 60 s once!
        let stallEffects = driver.sendRaw(.fired(epoch: epoch, audioBefore), at: audioBefore.dueMs)
        XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
        XCTAssertEqual(driver.machine.state.active?.chosen, false)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(stallEffects.routes(), [RouteChange(from: aID, to: nil)])
        let dropAlarm = stallEffects.armedAlarms(kind: .drop).first!
        XCTAssertEqual(dropAlarm.dueMs, audioBefore.dueMs + Timing.receiverDropTimeoutMs)

        // Running snapshot alone CANNOT clear stall or drop!
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "running", muted: false, muteRev: 0))),
            at: audioBefore.dueMs + 500
        )
        XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
        XCTAssertEqual(driver.machine.state.alarm(kind: .drop, link: aID), dropAlarm)

        // Sender deadline expires too while A is verified & running -> marks control delayed, keeps original drop alarm (armed once!).
        let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
        XCTAssertEqual(driver.machine.state.alarm(kind: .drop, link: aID), dropAlarm)
        XCTAssertTrue(driver.machine.isControlDelayed)

        // advancing audio packet recovers verified running A immediately WITHOUT waiting for a new snapshot,
        // cancels drop, arms audio deadline, and keeps control delayed until the next verified snapshot arrives.
        let recoverEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(50)), at: senderAlarm.dueMs + 100)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(driver.machine.state.active?.chosen, true)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertNil(driver.machine.state.alarm(kind: .drop, link: aID))
        XCTAssertEqual(recoverEffects.routes(), [RouteChange(from: nil, to: aID)])
        XCTAssertEqual(recoverEffects.armedAlarms(kind: .audio).first?.dueMs, senderAlarm.dueMs + 100 + Timing.receiverAudioDeadlineMs)
        XCTAssertTrue(driver.machine.isControlDelayed)

        // Subsequent verified running snapshot clears control-delayed state and rearms .sender without detaching route!
        let snapEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 4, ack: 1, capture: "running", muted: false, muteRev: 0))),
            at: senderAlarm.dueMs + 200
        )
        XCTAssertFalse(driver.machine.isControlDelayed)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(snapEffects.armedAlarms(kind: .sender).first?.dueMs, senderAlarm.dueMs + 200 + Timing.receiverSenderDeadlineMs)
    }

    func testDropExpiresWhileStalledClosesAAndLivePauseCancelsDrop() {
        // Case 1: Drop expires closes A.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let dropAlarm = driver.machine.state.alarm(kind: .drop, link: aID)!

            let dropEffects = driver.sendRaw(.fired(epoch: epoch, dropAlarm), at: dropAlarm.dueMs)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertTrue(dropEffects.linkEffects(for: aID).contains { $0.effect == .close })
            XCTAssertEqual(dropEffects.armedAlarms(kind: .outputStop).first?.dueMs, dropAlarm.dueMs + Timing.receiverOutputStopDelayMs)
        }

        // Case 2: Live pause cancels drop on stalled A.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            XCTAssertNotNil(driver.machine.state.alarm(kind: .drop, link: aID))

            let pauseEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: audioAlarm.dueMs + 500
            )
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.alarm(kind: .drop, link: aID))
            XCTAssertTrue(pauseEffects.cancelledAlarms(kind: .drop).count == 1)
        }
    }

    // MARK: - Rows 17, 18, 19: Output Lifecycle, Retries, Grace Period & Idle Observations

    func testRows17To19_OutputRetryNonOverlappingGracePeriodAndIdleObservation() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
        let outToken = driver.machine.state.outputToken

        // Output goes missing -> publishes output:false, arms retry 2000 ms once.
        let missEffects = driver.sendRaw(.output(token: outToken, .deviceMissing), at: 2_000)
        XCTAssertEqual(driver.machine.state.output, .deviceMissing)
        XCTAssertTrue(missEffects.sentControls(for: aID).contains {
            if case .health(_, _, _, _, output: false) = $0 { return true }
            return false
        })
        let retryAlarm = missEffects.armedAlarms(kind: .outputRetry).first!
        XCTAssertEqual(retryAlarm.dueMs, 2_000 + Timing.receiverOutputRetryDelayMs)

        // Device returns -> cancels retry, issues ONE open (starting).
        let returnEffects = driver.sendRaw(.deviceReturned, at: 2_500)
        let openToken = driver.machine.state.outputToken
        XCTAssertEqual(driver.machine.state.output, .starting)
        XCTAssertTrue(returnEffects.contains(.output(token: openToken, run: true)))
        XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

        // Second deviceReturned while open is in flight -> NO overlapping open request!
        XCTAssertTrue(driver.sendRaw(.deviceReturned, at: 2_550).isEmpty)

        // Open succeeds -> output running, publishes output:true!
        let runEffects = driver.sendRaw(.output(token: openToken, .running), at: 2_600)
        XCTAssertEqual(driver.machine.state.output, .running)
        XCTAssertTrue(runEffects.sentControls(for: aID).contains {
            if case .health(_, _, _, _, output: true) = $0 { return true }
            return false
        })

        // Last committed link lost -> keeps running unit across 5000 ms grace period!
        let closeEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.bye(seq: 2, reason: "stop"))), at: 3_000)
        XCTAssertEqual(driver.machine.state.output, .running)
        let stopAlarm = closeEffects.armedAlarms(kind: .outputStop).first!
        XCTAssertEqual(stopAlarm.dueMs, 3_000 + Timing.receiverOutputStopDelayMs)

        // Idle output observation (.deviceMissing) updates stored state ONLY and cannot schedule a retry!
        let idleObs = driver.sendRaw(.output(token: openToken, .deviceMissing), at: 3_500)
        XCTAssertTrue(idleObs.isEmpty)
        XCTAssertEqual(driver.machine.state.output, .deviceMissing)
        XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

        // Output stop expires -> stops output and advances outputToken!
        let stopEffects = driver.sendRaw(.fired(epoch: epoch, stopAlarm), at: stopAlarm.dueMs)
        XCTAssertEqual(driver.machine.state.output, .stopped)
        XCTAssertTrue(stopEffects.contains(.output(token: driver.machine.state.outputToken, run: false)))
    }

    func testOutputSurvivesGracePeriodWhenNewLinkCommitsInTime() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // Close A -> outputStop armed for 5000 ms, output stays .running.
        driver.sendRaw(.link(epoch: epoch, id: aID, .control(.bye(seq: 2, reason: "stop"))), at: 2_000)
        XCTAssertNotNil(driver.machine.state.alarm(kind: .outputStop, link: nil))
        XCTAssertEqual(driver.machine.state.output, .running)

        // New link commits within 2 seconds -> cancels outputStop, keeps running unit without reopening!
        let bID = driver.uuids.next()
        let ticket = driver.uuids.next()
        driver.sendRaw(.offer(id: bID, ticket: ticket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 4_000)
        // While still answering, outputStop is NOT cancelled yet!
        XCTAssertNotNil(driver.machine.state.alarm(kind: .outputStop, link: nil))

        driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 4_010)
        let commitEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))), at: 4_020)
        XCTAssertNil(driver.machine.state.alarm(kind: .outputStop, link: nil))
        XCTAssertTrue(commitEffects.cancelledAlarms(kind: .outputStop).count == 1)
        XCTAssertFalse(commitEffects.contains { if case .output = $0 { return true }; return false })
        XCTAssertEqual(driver.machine.state.output, .running)
    }

    // MARK: - Row 20: Sleep & Wake

    func testRow20_SleepStopsEverythingImmediatelyIgnoresWorkAndWakeRestartsListener() {
        var (driver, oldEpoch, aID) = makeReceivingReceiver(startMs: 1_000)
        let bID = driver.uuids.next()
        let ticket = driver.uuids.next()
        driver.sendRaw(.offer(id: bID, ticket: ticket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 1_200)
        driver.sendRaw(.pairing(true), at: 1_210)
        let oldListenerToken = driver.machine.state.listenerToken
        let oldOutputToken = driver.machine.state.outputToken

        let sleepEffects = driver.sendRaw(.sleep, at: 1_300)
        XCTAssertTrue(driver.machine.state.asleep)
        XCTAssertFalse(driver.machine.state.pairing)
        XCTAssertNil(driver.machine.state.active)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertTrue(driver.machine.state.alarms.isEmpty)
        XCTAssertEqual(driver.machine.state.listener, .stopped)
        XCTAssertEqual(driver.machine.state.output, .stopped)
        XCTAssertEqual(driver.machine.state.epoch, oldEpoch + 1)
        XCTAssertGreaterThan(driver.machine.state.listenerToken, oldListenerToken)
        XCTAssertGreaterThan(driver.machine.state.outputToken, oldOutputToken)

        XCTAssertTrue(sleepEffects.contains(.cancelPairing))
        XCTAssertTrue(sleepEffects.contains(.listen(token: driver.machine.state.listenerToken, port: nil)))
        XCTAssertTrue(sleepEffects.contains(.output(token: driver.machine.state.outputToken, run: false)))
        XCTAssertEqual(sleepEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertEqual(sleepEffects.replies(), [ReplyRecord(id: bID, ticket: ticket, reply: .close)])
        XCTAssertTrue(sleepEffects.sentControls(for: aID).contains {
            if case .bye(_, reason: "sleep") = $0 { return true }
            return false
        })

        // Work ignored while asleep (offers refused with .close).
        XCTAssertTrue(driver.sendRaw(.pathChanged, at: 1_400).isEmpty)
        XCTAssertTrue(driver.sendRaw(.deviceReturned, at: 1_410).isEmpty)
        XCTAssertTrue(driver.sendRaw(.output(token: oldOutputToken, .running), at: 1_420).isEmpty)
        let sleepOfferT = driver.uuids.next()
        let sleepOfferID = driver.uuids.next()
        let sleepOffer = driver.sendRaw(
            .offer(id: sleepOfferID, ticket: sleepOfferT, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_430
        )
        XCTAssertEqual(sleepOffer, [.reply(id: sleepOfferID, ticket: sleepOfferT, .close)])

        // Wake resumes listener and arms 30 s recheck.
        let wakeEffects = driver.sendRaw(.wake, at: 5_000)
        XCTAssertFalse(driver.machine.state.asleep)
        XCTAssertTrue(wakeEffects.contains(.listen(token: driver.machine.state.listenerToken, port: Timing.defaultPort)))
        XCTAssertEqual(wakeEffects.armedAlarms(kind: .recheck).first?.dueMs, 5_000 + Timing.receiverRecheckIntervalMs)
    }

    // MARK: - Early, Late, Cancelled Timers, Verification Loss & Boundary Mismatch

    func testEarlyLateCancelledTimersAndHealthNoCatchUp() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        let healthAlarm = driver.machine.state.alarm(kind: .health, link: aID)!

        // Early wake rearms for exact same dueMs with new token without sending health!
        let earlyEffects = driver.sendRaw(.fired(epoch: epoch, healthAlarm), at: healthAlarm.dueMs - 50)
        XCTAssertTrue(earlyEffects.sentControls(for: aID).isEmpty)
        let rearmed = earlyEffects.armedAlarms(kind: .health).first!
        XCTAssertEqual(rearmed.dueMs, healthAlarm.dueMs)
        XCTAssertNotEqual(rearmed.token, healthAlarm.token)

        // Old token ignored!
        XCTAssertTrue(driver.sendRaw(.fired(epoch: epoch, healthAlarm), at: healthAlarm.dueMs).isEmpty)

        // Late expiry sends health ONCE and rearms from nowMs (no catch-up)!
        let lateTime = healthAlarm.dueMs + 3_000
        let lateEffects = driver.sendRaw(.fired(epoch: epoch, rearmed), at: lateTime)
        XCTAssertEqual(lateEffects.sentControls(for: aID).count, 1)
        XCTAssertEqual(lateEffects.armedAlarms(kind: .health).first?.dueMs, lateTime + Timing.receiverHealthIntervalMs)

        // Stale verify timeout after B already promoted to A is ignored!
        let verifyOld = Alarm(kind: .verify, link: aID, token: 999, dueMs: lateTime)
        XCTAssertTrue(driver.sendRaw(.fired(epoch: epoch, verifyOld), at: lateTime + 10).isEmpty)
        XCTAssertEqual(driver.machine.state.active?.id, aID)
    }

    func testLostVerificationSilencesRouteAndBoundaryMismatchClosesLink() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // Lost verification (selected == nil) silences route immediately, keeps watchdogs running!
        let audioBefore = driver.machine.state.alarm(kind: .audio, link: aID)!
        let unverifyEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)),
            at: 1_200
        )
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(unverifyEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioBefore)

        // Packets while unverified cannot re-route!
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(5)), at: 1_250)
        XCTAssertNil(driver.machine.routedLinkID)

        // Re-verify -> still unrouted until fresh packet arrives!
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
            at: 1_300
        )
        XCTAssertNil(driver.machine.routedLinkID)
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(6)), at: 1_320)
        XCTAssertEqual(driver.machine.routedLinkID, aID)

        // Boundary mismatch increments violations, notifies, silences route, and closes link!
        let mismatchEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: LinkBoundary(local: "192.168.1.9", remote: "100.64.0.1", index: 9))),
            at: 1_400
        )
        XCTAssertEqual(driver.machine.state.violations, 1)
        XCTAssertNil(driver.machine.state.active)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(mismatchEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertTrue(mismatchEffects.linkEffects(for: aID).contains { $0.effect == .close })
    }

    func testControlProtocolErrorsAndPingPong() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // Ping replies with pong.
        let pongEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.ping(seq: 2, ns: 987_654))), at: 1_150)
        XCTAssertTrue(pongEffects.sentControls(for: aID).contains {
            if case .pong(_, ns: 987_654) = $0 { return true }
            return false
        })

        // Stale seq dropped.
        XCTAssertTrue(driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))), at: 1_160).isEmpty)

        // Terminal capture closes link.
        let termEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "permissionDenied", muted: false, muteRev: 0))), at: 1_170)
        XCTAssertNil(driver.machine.state.active)
        XCTAssertTrue(termEffects.linkEffects(for: aID).contains { $0.effect == .close })

        // Wrong direction (.health on Receiver) closes link.
        var (driver2, epoch2, aID2) = makeReceivingReceiver(startMs: 2_000)
        let wrongDir = driver2.sendRaw(.link(epoch: epoch2, id: aID2, .control(.health(seq: 2, ack: 1, rx: 1, selected: true, output: true))), at: 2_100)
        XCTAssertNil(driver2.machine.state.active)
        XCTAssertTrue(wrongDir.linkEffects(for: aID2).contains { $0.effect == .close })

        // Unknown capture state string closes link.
        var (driver3, epoch3, aID3) = makeReceivingReceiver(startMs: 3_000)
        let badCap = driver3.sendRaw(.link(epoch: epoch3, id: aID3, .control(.state(seq: 2, ack: 1, capture: "bogusState", muted: false, muteRev: 0))), at: 3_100)
        XCTAssertNil(driver3.machine.state.active)
        XCTAssertTrue(badCap.linkEffects(for: aID3).contains { $0.effect == .close })
    }

    func testStagedBVerifySenderAudioTimeoutsAndDuplicateSessionBusy() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
        let activeSession = driver.machine.state.active!.session

        // Duplicate live session returns signed 4 (.busy).
        let dupID = driver.uuids.next()
        let dupTicket = driver.uuids.next()
        let dupEffects = driver.sendRaw(
            .offer(id: dupID, ticket: dupTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: activeSession, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_150
        )
        XCTAssertEqual(dupEffects.replies(), [ReplyRecord(id: dupID, ticket: dupTicket, reply: .busy)])

        // Store failure surfaces without changing active revision or closing A.
        let storeEffects = driver.sendRaw(.storeFailed("disk full"), at: 1_160)
        XCTAssertEqual(storeEffects, [.notify("disk full")])
        XCTAssertEqual(driver.machine.state.active?.id, aID)

        // Port change via .boot(newPort) updates port and reconciles listener.
        let portEffects = driver.sendRaw(.boot(48_000), at: 1_170)
        XCTAssertEqual(driver.machine.state.port, 48_000)
        XCTAssertTrue(portEffects.contains(.listen(token: driver.machine.state.listenerToken, port: 48_000)))
        driver.sendRaw(
            .listener(
                token: driver.machine.state.listenerToken,
                .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: 48_000),
                invalidLinks: []
            ),
            at: 1_180
        )

        // Verify expires on B -> removes B only, preserves A!
        let b1 = stageVerifiedB(in: &driver, baseMs: 1_200)
        let b1Verify = driver.machine.state.alarm(kind: .verify, link: b1)!
        let vEffects = driver.sendRaw(.fired(epoch: epoch, b1Verify), at: b1Verify.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.active?.id, aID)
        XCTAssertTrue(vEffects.linkEffects(for: b1).contains { $0.effect == .close })

        // Sender deadline expires on B -> removes B only, preserves A!
        let b2 = stageVerifiedB(in: &driver, baseMs: 7_000)
        let b2Sender = driver.machine.state.alarm(kind: .sender, link: b2)!
        let sEffects = driver.sendRaw(.fired(epoch: epoch, b2Sender), at: b2Sender.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.active?.id, aID)
        XCTAssertTrue(sEffects.linkEffects(for: b2).contains { $0.effect == .close })

        // Audio deadline expires on B -> removes B only, preserves A!
        let b3 = stageVerifiedB(in: &driver, baseMs: 11_000)
        driver.sendRaw(.link(epoch: epoch, id: b3, .control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0))), at: 11_050)
        let b3Audio = driver.machine.state.alarm(kind: .audio, link: b3)!
        let aEffects = driver.sendRaw(.fired(epoch: epoch, b3Audio), at: b3Audio.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.active?.id, aID)
        XCTAssertTrue(aEffects.linkEffects(for: b3).contains { $0.effect == .close })
    }

    func testOutputRetryExpiryRearmsOnFailureAndPausedAResumeEntersVerifying() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
        let outToken = driver.machine.state.outputToken

        // Output fails -> arms outputRetry 2000 ms.
        let failEffects = driver.sendRaw(.output(token: outToken, .failed("AUHAL err")), at: 1_200)
        let retryAlarm = failEffects.armedAlarms(kind: .outputRetry).first!
        XCTAssertEqual(retryAlarm.dueMs, 1_200 + Timing.receiverOutputRetryDelayMs)

        // Early wake rearms for same dueMs without issuing open!
        let early = driver.sendRaw(.fired(epoch: epoch, retryAlarm), at: retryAlarm.dueMs - 100)
        XCTAssertEqual(driver.machine.state.outputToken, outToken)
        let rearmed = early.armedAlarms(kind: .outputRetry).first!
        XCTAssertEqual(rearmed.dueMs, retryAlarm.dueMs)

        // Retry expires -> requests open!
        let openEffects = driver.sendRaw(.fired(epoch: epoch, rearmed), at: rearmed.dueMs)
        let newOutToken = driver.machine.state.outputToken
        XCTAssertTrue(openEffects.contains(.output(token: newOutToken, run: true)))

        // Open fails again -> rearms outputRetry from result!
        let fail2 = driver.sendRaw(.output(token: newOutToken, .deviceMissing), at: rearmed.dueMs + 50)
        XCTAssertEqual(fail2.armedAlarms(kind: .outputRetry).first?.dueMs, rearmed.dueMs + 50 + Timing.receiverOutputRetryDelayMs)

        // Pause A -> silences route immediately, cancels audio; resume -> enters .verifying with 1500 ms audio deadline!
        let pauseEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "interrupted", muted: false, muteRev: 0))), at: rearmed.dueMs + 100)
        XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(pauseEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertNil(driver.machine.state.alarm(kind: .audio, link: aID))

        let resumeEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "running", muted: false, muteRev: 0))), at: rearmed.dueMs + 200)
        XCTAssertEqual(driver.machine.state.active?.phase, .verifying)
        XCTAssertNil(driver.machine.routedLinkID) // Not routed until fresh audio arrives!
        XCTAssertEqual(resumeEffects.armedAlarms(kind: .audio).first?.dueMs, rearmed.dueMs + 200 + Timing.receiverAudioDeadlineMs)

        // Fresh audio packet routes A again!
        let audioEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: rearmed.dueMs + 250)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(audioEffects.routes(), [RouteChange(from: nil, to: aID)])
    }

    // MARK: - Continued playout with armed audio deadline, never unwatched

    func testUnverifiedSnapshotAfterControlExpiryDoesNotLeaveSenderWatchdogDisarmed() {
        // Part A: Sequence —, re-verification + advancing RTP
        // restores playout immediately with an armed .audio deadline (never an unwatched route) and
        // marks control delayed until a fresh verified snapshot arrives.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

            // 1. A loses verification while watchdogs remain armed.
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)),
                at: 1_200
            )
            XCTAssertNil(driver.machine.routedLinkID)

            // 2. A's sender deadline expires while unverified -> stalled, drop armed, no sender alarm, control marked delayed.
            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
            XCTAssertNil(driver.machine.state.alarm(kind: .sender, link: aID))
            XCTAssertNotNil(driver.machine.state.alarm(kind: .drop, link: aID))
            XCTAssertTrue(driver.machine.isControlDelayed)

            // 3. Running snapshot arrives while A is STILL unverified -> does not rearm .sender or clear controlDelayed.
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))),
                at: senderAlarm.dueMs + 100
            )
            XCTAssertNil(driver.machine.state.alarm(kind: .sender, link: aID))
            XCTAssertTrue(driver.machine.isControlDelayed)

            // 4. A re-verifies -> still unrouted until audio advances beyond baseline.
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                at: senderAlarm.dueMs + 200
            )
            XCTAssertNil(driver.machine.routedLinkID)

            // 5. RTP packet arrives without a fresh verified snapshot since control expiry:
            //    A is verified and running, so playout resumes immediately with
            //    an armed 1500 ms .audio deadline, .drop cancelled, and control still marked delayed!
            let rtpTime = senderAlarm.dueMs + 250
            let rtpEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .packets(2)),
                at: rtpTime
            )
            XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)
            XCTAssertEqual(driver.machine.routedLinkID, aID)
            XCTAssertEqual(rtpEffects.routes(), [RouteChange(from: nil, to: aID)])
            XCTAssertNil(driver.machine.state.alarm(kind: .drop, link: aID))
            XCTAssertTrue(driver.machine.isControlDelayed)
            let armedAudio = driver.machine.state.alarm(kind: .audio, link: aID)
            XCTAssertNotNil(armedAudio, "Routed link must always have an armed .audio deadline (never unwatched)")
            XCTAssertEqual(armedAudio?.dueMs, rtpTime + Timing.receiverAudioDeadlineMs)

            // 6. If audio stops while control remains silent, the armed .audio watchdog stops playout and arms .drop!
            let audioStopEffects = driver.sendRaw(.fired(epoch: epoch, armedAudio!), at: armedAudio!.dueMs)
            XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
            XCTAssertEqual(driver.machine.state.active?.chosen, false)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertEqual(audioStopEffects.routes(), [RouteChange(from: aID, to: nil)])
            XCTAssertNotNil(driver.machine.state.alarm(kind: .drop, link: aID))
        }

        // Part B: Same sequence through step 5, then a fresh verified snapshot clears controlDelayed
        // and rearms .sender; if .sender later expires while verified & running, playout STILL continues
        // with the armed .audio deadline (late control never silences).
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            driver.sendRaw(.link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)), at: 1_200)
            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))), at: senderAlarm.dueMs + 100)
            driver.sendRaw(.link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)), at: senderAlarm.dueMs + 200)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: senderAlarm.dueMs + 250)
            XCTAssertEqual(driver.machine.routedLinkID, aID)
            XCTAssertTrue(driver.machine.isControlDelayed)

            // Fresh verified running snapshot clears controlDelayed and rearms .sender.
            let freshSnapTime = senderAlarm.dueMs + 300
            let snapEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "running", muted: false, muteRev: 0))),
                at: freshSnapTime
            )
            XCTAssertFalse(driver.machine.isControlDelayed)
            XCTAssertNil(driver.machine.state.message)
            let newSenderAlarm = snapEffects.armedAlarms(kind: .sender).first!
            XCTAssertEqual(newSenderAlarm.dueMs, freshSnapTime + Timing.receiverSenderDeadlineMs)

            // Keep audio advancing past newSenderAlarm.dueMs -> .sender fires while verified & running:
            // marks controlDelayed, does NOT detach route, does NOT clear selection, does NOT arm .drop!
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(3)), at: newSenderAlarm.dueMs - 100)
            let lateControlEffects = driver.sendRaw(.fired(epoch: epoch, newSenderAlarm), at: newSenderAlarm.dueMs)
            XCTAssertTrue(driver.machine.isControlDelayed)
            XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)
            XCTAssertEqual(driver.machine.routedLinkID, aID)
            XCTAssertTrue(lateControlEffects.routes().isEmpty)
            XCTAssertNil(driver.machine.state.alarm(kind: .drop, link: aID))
            XCTAssertNotNil(driver.machine.state.alarm(kind: .audio, link: aID))
        }
    }

    // MARK: - Never advertise an unverified incumbent as selected

    func testVerificationLossClearsSelectionInPeriodicAndOutputHealthUntilFreshProof() {
        // Case A: Running incumbent loses verification -> immediate, periodic, and output health report selected=false
        // even across re-verification until qualifying audio arrives.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)

            // Lose verification (asymmetric: selected pair becomes nil while RTP may keep arriving).
            let lossEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)),
                at: 1_200
            )
            XCTAssertEqual(driver.machine.state.active?.chosen, false)
            XCTAssertNil(driver.machine.routedLinkID)
            guard let immediateHealth = lossEffects.sentControls(for: aID).first else {
                return XCTFail("Expected immediate health with selected: false on verification loss")
            }
            guard case .health(_, _, _, selected: false, _) = immediateHealth else {
                return XCTFail("Expected immediate health on verification loss to have selected: false, got \(immediateHealth)")
            }

            // Periodic health tick while unverified MUST report selected=false (even after RTP counts increase).
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(5)), at: 1_300)
            let healthAlarm = driver.machine.state.alarm(kind: .health, link: aID)!
            let tickEffects = driver.sendRaw(.fired(epoch: epoch, healthAlarm), at: healthAlarm.dueMs)
            let tickHealth = tickEffects.sentControls(for: aID).first
            XCTAssertNotNil(tickHealth)
            if case let .health(_, _, rx, selected, _) = tickHealth {
                XCTAssertEqual(rx, 5)
                XCTAssertFalse(selected, "Periodic health must not advertise unverified A as selected")
            } else {
                XCTFail("Expected health control")
            }

            // Output-triggered health while unverified MUST also report selected=false.
            let outToken = driver.machine.state.outputToken
            let outMissEffects = driver.sendRaw(.output(token: outToken, .deviceMissing), at: healthAlarm.dueMs + 50)
            if case let .health(_, _, _, selected, output) = outMissEffects.sentControls(for: aID).first {
                XCTAssertFalse(selected, "Output-triggered health must not advertise unverified A as selected")
                XCTAssertFalse(output)
            } else {
                XCTFail("Expected health control on output loss")
            }
            driver.sendRaw(.deviceReturned, at: healthAlarm.dueMs + 100)
            let outRunEffects = driver.sendRaw(.output(token: driver.machine.state.outputToken, .running), at: healthAlarm.dueMs + 120)
            if case let .health(_, _, _, selected, output) = outRunEffects.sentControls(for: aID).first {
                XCTAssertFalse(selected, "Output-running health must not advertise unverified A as selected")
                XCTAssertTrue(output)
            } else {
                XCTFail("Expected health control on output running")
            }

            // Re-verify A without qualifying audio yet -> periodic health STILL reports selected=false!
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                at: healthAlarm.dueMs + 150
            )
            XCTAssertEqual(driver.machine.state.active?.chosen, false)
            let healthAlarm2 = driver.machine.state.alarm(kind: .health, link: aID)!
            let postReverifyTick = driver.sendRaw(.fired(epoch: epoch, healthAlarm2), at: healthAlarm2.dueMs)
            if case let .health(_, _, _, selected, _) = postReverifyTick.sentControls(for: aID).first {
                XCTAssertFalse(selected, "Selection must stay false after re-verification until fresh proof arrives")
            } else {
                XCTFail("Expected health control")
            }

            // Fresh qualifying audio packet restores selection and routes A!
            let audioEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(6)), at: healthAlarm2.dueMs + 20)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)
            XCTAssertEqual(driver.machine.routedLinkID, aID)
            XCTAssertTrue(audioEffects.sentControls(for: aID).contains {
                if case .health(_, _, rx: 6, selected: true, output: true) = $0 { return true }
                return false
            })
        }

        // Case B: Paused incumbent loses verification -> selection cleared until re-verified + current verified pause.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "interrupted", muted: false, muteRev: 0))), at: 1_150)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)

            driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)),
                at: 1_200
            )
            XCTAssertEqual(driver.machine.state.active?.chosen, false)

            // Re-verify -> still unselected until a current verified pause snapshot arrives.
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                at: 1_300
            )
            let healthAlarm = driver.machine.state.alarm(kind: .health, link: aID)!
            let tickEffects = driver.sendRaw(.fired(epoch: epoch, healthAlarm), at: healthAlarm.dueMs)
            if case let .health(_, _, _, selected, _) = tickEffects.sentControls(for: aID).first {
                XCTAssertFalse(selected)
            } else {
                XCTFail("Expected health control")
            }

            // Current verified pause snapshot restores selection and emits selected=true.
            let pauseRestore = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: healthAlarm.dueMs + 50
            )
            XCTAssertEqual(driver.machine.state.active?.chosen, true)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertTrue(pauseRestore.sentControls(for: aID).contains {
                if case .health(_, _, _, selected: true, _) = $0 { return true }
                return false
            })
        }
    }

    // MARK: - Listener invalidation must not promote an invalid paused staged B

    func testListenerInvalidationRemovesBothInvalidAAndInvalidPausedBWithoutPromotion() {
        // Case A: Both A and verified paused B listed in invalidLinks.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 1_200)
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: 1_260
            )
            XCTAssertEqual(driver.machine.state.active?.id, aID)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.phase, .paused)

            let token = driver.machine.state.listenerToken
            let invEffects = driver.sendRaw(
                .listener(token: token, .unavailable("tailscale down"), invalidLinks: [aID, bID]),
                at: 1_300
            )
            XCTAssertNil(driver.machine.state.active, "Invalid paused B must not survive as A via promotion")
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertTrue(invEffects.linkEffects(for: aID).contains { $0.effect == .close })
            XCTAssertTrue(invEffects.linkEffects(for: bID).contains { $0.effect == .close })
            XCTAssertEqual(invEffects.armedAlarms(kind: .outputStop).first?.dueMs, 1_300 + Timing.receiverOutputStopDelayMs)
        }

        // Case B: Listener rebinds to a new Tailscale address/index that invalidates both A and paused B via boundary check.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 2_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 2_200)
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: 2_260
            )

            let token = driver.machine.state.listenerToken
            let rebindEffects = driver.sendRaw(
                .listener(
                    token: token,
                    .listening(address: "100.64.99.99", index: 42, port: Timing.defaultPort),
                    invalidLinks: []
                ),
                at: 2_300
            )
            XCTAssertNil(driver.machine.state.active, "Boundary-invalid paused B must not survive as A via promotion")
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertTrue(rebindEffects.linkEffects(for: aID).contains { $0.effect == .close })
            XCTAssertTrue(rebindEffects.linkEffects(for: bID).contains { $0.effect == .close })
        }

        // Case C: Only A is invalidated while paused B remains valid -> paused B still promotes cleanly.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 3_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 3_200)
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: 3_260
            )

            let token = driver.machine.state.listenerToken
            let partialEffects = driver.sendRaw(
                .listener(
                    token: token,
                    .listening(
                        address: TestFixtures.receiverBoundary.localAddress,
                        index: TestFixtures.receiverBoundary.localInterfaceIndex,
                        port: Timing.defaultPort
                    ),
                    invalidLinks: [aID]
                ),
                at: 3_300
            )
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(partialEffects.linkEffects(for: aID).contains { $0.effect == .close })
            XCTAssertFalse(partialEffects.linkEffects(for: bID).contains { $0.effect == .close })
        }
    }

    // MARK: - Creation completion consumed once & answerReady only after answer dispatch

    func testDuplicateCreatedAndPrematureAnswerReadyAreIgnored() {
        var driver = makeBootedReceiver(startMs: 1_000)
        let epoch = driver.machine.state.epoch
        let bID = driver.uuids.next()
        let ticket = driver.uuids.next()

        driver.sendRaw(
            .offer(
                id: bID,
                ticket: ticket,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: driver.uuids.next(),
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: 1_020
        )
        XCTAssertEqual(driver.machine.state.staged?.phase, .answering)

        // Premature .answerReady (success or failure) BEFORE .created(.success) must be ignored!
        let prematureSuccess = driver.sendRaw(
            .link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
            at: 1_025
        )
        XCTAssertTrue(prematureSuccess.isEmpty, "Premature answerReady(.success) before creation must be ignored")
        XCTAssertEqual(driver.machine.state.staged?.phase, .answering)
        XCTAssertFalse(driver.machine.state.staged!.committed)
        XCTAssertEqual(driver.machine.state.output, .stopped)

        let prematureFailure = driver.sendRaw(
            .link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .failure(.internalError))),
            at: 1_026
        )
        XCTAssertTrue(prematureFailure.isEmpty, "Premature answerReady(.failure) before creation must be ignored")
        XCTAssertEqual(driver.machine.state.staged?.id, bID)

        // First .created(.success) dispatches exactly one .answer operation.
        let createdEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
        XCTAssertEqual(
            createdEffects.linkEffects(for: bID).map(\.effect),
            [.answer(ticket: ticket, revision: TestFixtures.revision1, offer: TestFixtures.offerSDP)]
        )

        // Duplicate .created(.success) must NOT dispatch a second .answer!
        let dupCreatedEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_035)
        XCTAssertTrue(dupCreatedEffects.isEmpty, "Duplicate .created(.success) must not start a second answer operation")

        // Late .created(.failure) after creation succeeded must NOT destroy the ongoing negotiation!
        let lateCreatedFailure = driver.sendRaw(.link(epoch: epoch, id: bID, .created(.failure(.internalError))), at: 1_036)
        XCTAssertTrue(lateCreatedFailure.isEmpty, "Late .created(.failure) after success must be ignored")
        XCTAssertEqual(driver.machine.state.staged?.id, bID)
        XCTAssertEqual(driver.machine.state.staged?.phase, .answering)

        // Now legitimate .answerReady commits B cleanly once.
        let commitEffects = driver.sendRaw(
            .link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
            at: 1_040
        )
        XCTAssertEqual(driver.machine.state.staged?.phase, .verifying)
        XCTAssertTrue(driver.machine.state.staged!.committed)
        XCTAssertEqual(commitEffects.replies(), [ReplyRecord(id: bID, ticket: ticket, reply: .answer(TestFixtures.answerSDP))])

        // Late duplicate .answerReady after commit is also ignored.
        let dupAnswerReady = driver.sendRaw(
            .link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
            at: 1_045
        )
        XCTAssertTrue(dupAnswerReady.isEmpty)
    }

    // MARK: - Clear stall diagnostics on recovery/replacement/removal, preserve store/listener errors

    func testStallErrorsClearedOnRecoveryPausedRecoveryReplacementAndRemovalWhilePreservingStoreErrors() {
        // Case A: Audio stall cleared on audio recovery; unrelated store error preserved.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            XCTAssertEqual(driver.machine.state.message, "Missing audio from iPad")

            // Unrelated staged B failing does NOT clear A's stall diagnostic.
            let bFailID = stageVerifiedB(in: &driver, baseMs: audioAlarm.dueMs + 50)
            driver.sendRaw(.link(epoch: epoch, id: bFailID, .closed(.timeout)), at: audioAlarm.dueMs + 100)
            XCTAssertEqual(driver.machine.state.message, "Missing audio from iPad")

            // Audio recovery clears stall diagnostic.
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: audioAlarm.dueMs + 150)
            XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
            XCTAssertNil(driver.machine.state.message, "Stall diagnostic must be cleared on audio recovery")

            // Unrelated store error is preserved across subsequent normal packets and idle removal.
            driver.sendRaw(.storeFailed("keychain unavailable"), at: audioAlarm.dueMs + 200)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(3)), at: audioAlarm.dueMs + 250)
            XCTAssertEqual(driver.machine.state.message, "keychain unavailable")
            driver.sendRaw(.link(epoch: epoch, id: aID, .control(.bye(seq: 2, reason: "stop"))), at: audioAlarm.dueMs + 300)
            XCTAssertEqual(driver.machine.state.message, "keychain unavailable")
        }

        // Case B: Paused control stall cleared on paused recovery, preserving listener error state;
        // and impaired control-delayed diagnostic cleared on next snapshot while preserving listener error state.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 2_000)
            // Pause A so .sender expiry triggers a real missing-control stall (known pause keeps existing rule).
            driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "interrupted", muted: false, muteRev: 0))), at: 2_150)
            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
            XCTAssertEqual(driver.machine.state.message, "Missing control from iPad")

            // Simulate a listener port conflict alongside the stalled link.
            driver.sendRaw(.listener(token: driver.machine.state.listenerToken, .portInUse(Timing.defaultPort), invalidLinks: []), at: senderAlarm.dueMs + 50)
            XCTAssertEqual(driver.machine.state.listener, .portInUse(Timing.defaultPort))

            // Paused recovery clears stall diagnostic while preserving listener error state.
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: senderAlarm.dueMs + 100
            )
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.message, "Stall diagnostic must be cleared on paused recovery")
            XCTAssertEqual(driver.machine.state.listener, .portInUse(Timing.defaultPort))
        }

        // Case C: Audio stall cleared on replacement by B.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 3_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            XCTAssertEqual(driver.machine.state.message, "Missing audio from iPad")

            let bID = stageVerifiedB(in: &driver, baseMs: audioAlarm.dueMs + 50)
            driver.sendRaw(.link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0))), at: audioAlarm.dueMs + 100)
            driver.sendRaw(.link(epoch: epoch, id: bID, .packets(1)), at: audioAlarm.dueMs + 120)
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertNil(driver.machine.state.message, "Stall diagnostic must be cleared when B replaces stalled A")
        }

        // Case D: Audio stall cleared on removal to idle (drop expiry), while preserving storeFailed if it replaced the message.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 4_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            XCTAssertEqual(driver.machine.state.message, "Missing audio from iPad")

            let dropAlarm = driver.machine.state.alarm(kind: .drop, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, dropAlarm), at: dropAlarm.dueMs)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.message, "Stall diagnostic must be cleared on removal to idle")
        }

        // Case E: Store error arriving while A is stalled is preserved after A recovers.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 5_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            driver.sendRaw(.storeFailed("disk full"), at: audioAlarm.dueMs + 50)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: audioAlarm.dueMs + 100)
            XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
            XCTAssertEqual(driver.machine.state.message, "disk full", "Unrelated store error must be preserved on recovery")
        }
    }

    // MARK: - Replacing an unverified staged link on retry & ignoring late events

    func testUnverifiedStagedReplacementAndLateReplacedLinkEventsIgnored() {
        // Case A: Lost Answer scenario — committed, unverified staged B1 (.verifying, rx==0) is replaced
        // by a new Offer from the same peer & active revision with a new session.
        // Every possible late event of replaced B1 must have zero effect!
        do {
            var driver = makeBootedReceiver(startMs: 1_000)
            let epoch = driver.machine.state.epoch
            let b1 = driver.uuids.next()
            let t1 = driver.uuids.next()
            let s1 = driver.uuids.next()

            driver.sendRaw(
                .offer(id: b1, ticket: t1, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: s1, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 1_020
            )
            driver.sendRaw(.link(epoch: epoch, id: b1, .created(.success(()))), at: 1_030)
            driver.sendRaw(
                .link(epoch: epoch, id: b1, .answerReady(ticket: t1, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
                at: 1_040
            )
            let outToken = driver.machine.state.outputToken
            driver.sendRaw(.output(token: outToken, .running), at: 1_045)
            // Answer write succeeded locally, but Answer was lost on the wire: B1 stays committed, unverified, rx==0.
            driver.sendRaw(.replied(id: b1, ticket: t1, .success(())), at: 1_050)
            let b1VerifyAlarm = driver.machine.state.alarm(kind: .verify, link: b1)!
            XCTAssertEqual(driver.machine.state.staged?.id, b1)
            XCTAssertEqual(driver.machine.state.staged?.phase, .verifying)
            XCTAssertFalse(driver.machine.state.staged!.isVerified)

            // Malformed SDP on retry does NOT replace B1 (rejects .internalError and preserves B1).
            let badID = driver.uuids.next()
            let badTicket = driver.uuids.next()
            let badEffects = driver.sendRaw(
                .offer(id: badID, ticket: badTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: Data()),
                at: 2_000
            )
            XCTAssertEqual(badEffects.replies(), [ReplyRecord(id: badID, ticket: badTicket, reply: .internalError)])
            XCTAssertEqual(driver.machine.state.staged?.id, b1)

            // Offer from a different peer gets .busy and preserves B1.
            let otherID = driver.uuids.next()
            let otherTicket = driver.uuids.next()
            let otherEffects = driver.sendRaw(
                .offer(id: otherID, ticket: otherTicket, peer: TestFixtures.otherPeerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 2_010
            )
            XCTAssertEqual(otherEffects.replies(), [ReplyRecord(id: otherID, ticket: otherTicket, reply: .busy)])
            XCTAssertEqual(driver.machine.state.staged?.id, b1)

            // Same peer, same revision, SAME session s1 gets .busy and preserves B1.
            let dupSID = driver.uuids.next()
            let dupSTicket = driver.uuids.next()
            let dupSEffects = driver.sendRaw(
                .offer(id: dupSID, ticket: dupSTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: s1, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 2_020
            )
            XCTAssertEqual(dupSEffects.replies(), [ReplyRecord(id: dupSID, ticket: dupSTicket, reply: .busy)])
            XCTAssertEqual(driver.machine.state.staged?.id, b1)

            // Same peer, same active revision, NEW session s2 REPLACES B1 immediately!
            let b2 = driver.uuids.next()
            let t2 = driver.uuids.next()
            let s2 = driver.uuids.next()
            let replaceEffects = driver.sendRaw(
                .offer(id: b2, ticket: t2, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: s2, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 3_500
            )
            XCTAssertEqual(driver.machine.state.staged?.id, b2)
            XCTAssertEqual(driver.machine.state.staged?.session, s2)
            XCTAssertEqual(driver.machine.state.staged?.phase, .answering)
            XCTAssertEqual(driver.machine.state.staged?.ticket, t2)
            // Old B1 closed, old verify timer cancelled, no duplicate reply on already-replied t1, new B2 created + answer armed!
            XCTAssertTrue(replaceEffects.linkEffects(for: b1).contains { $0.effect == .close })
            XCTAssertEqual(replaceEffects.cancelledAlarms(kind: .verify), [b1VerifyAlarm])
            XCTAssertTrue(replaceEffects.replies().isEmpty, "Already-replied committed B1 ticket must not be replied to again")
            XCTAssertTrue(replaceEffects.linkEffects(for: b2).contains { $0.effect == .create(TestFixtures.receiverBoundary) })
            XCTAssertEqual(replaceEffects.armedAlarms(kind: .answer).first?.link, b2)

            // Exhaustively deliver EVERY late event of replaced link B1: ALL must have zero effect!
            let stateBeforeLate = driver.machine.state
            let routedBeforeLate = driver.machine.routedLinkID

            let lateEvents: [Event] = [
                .cancelled(id: b1, ticket: t1),
                .replied(id: b1, ticket: t1, .success(())),
                .replied(id: b1, ticket: t1, .failure(.timeout)),
                .link(epoch: epoch, id: b1, .created(.success(()))),
                .link(epoch: epoch, id: b1, .created(.failure(.internalError))),
                .link(epoch: epoch, id: b1, .answerReady(ticket: t1, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
                .link(epoch: epoch, id: b1, .answerReady(ticket: t1, revision: TestFixtures.revision1, .failure(.noCandidate))),
                .link(epoch: epoch, id: b1, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                .link(epoch: epoch, id: b1, .transport(iceConnected: true, dtlsConnected: true, selected: LinkBoundary(local: "192.168.1.9", remote: "100.64.0.1", index: 9))),
                .link(epoch: epoch, id: b1, .channelOpen),
                .link(epoch: epoch, id: b1, .control(.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0))),
                .link(epoch: epoch, id: b1, .control(.bye(seq: 2, reason: "stop"))),
                .link(epoch: epoch, id: b1, .packets(5)),
                .link(epoch: epoch, id: b1, .closed(.timeout)),
                .link(epoch: epoch, id: b1, .closed(.boundaryViolation)),
                .fired(epoch: epoch, b1VerifyAlarm),
            ]
            for (idx, lateEvent) in lateEvents.enumerated() {
                let lateEffects = driver.sendRaw(lateEvent, at: 3_510 + UInt64(idx))
                XCTAssertTrue(lateEffects.isEmpty, "Late event \(idx) for replaced B1 must produce no effects, got \(lateEffects)")
                XCTAssertEqual(driver.machine.state, stateBeforeLate, "Late event \(idx) for replaced B1 must not mutate state")
                XCTAssertEqual(driver.machine.routedLinkID, routedBeforeLate)
            }

            // B2 completes cleanly and keeps the running output across the grace interval.
            driver.sendRaw(.link(epoch: epoch, id: b2, .created(.success(()))), at: 3_550)
            let b2Commit = driver.sendRaw(
                .link(epoch: epoch, id: b2, .answerReady(ticket: t2, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
                at: 3_560
            )
            XCTAssertEqual(b2Commit.replies(), [ReplyRecord(id: b2, ticket: t2, reply: .answer(TestFixtures.answerSDP))])
            XCTAssertEqual(driver.machine.state.output, .running)
            XCTAssertNil(driver.machine.state.alarm(kind: .outputStop, link: nil))
        }

        // Case B: Unverified .answering B1 (pending ticket) is replaced -> old ticket resolved .close, old answer timer cancelled.
        do {
            var driver = makeBootedReceiver(startMs: 2_000)
            let epoch = driver.machine.state.epoch
            let b1 = driver.uuids.next()
            let t1 = driver.uuids.next()
            let s1 = driver.uuids.next()

            driver.sendRaw(
                .offer(id: b1, ticket: t1, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: s1, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 2_020
            )
            let b1AnswerAlarm = driver.machine.state.alarm(kind: .answer, link: b1)!

            let b2 = driver.uuids.next()
            let t2 = driver.uuids.next()
            let s2 = driver.uuids.next()
            let replaceEffects = driver.sendRaw(
                .offer(id: b2, ticket: t2, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: s2, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 2_100
            )
            XCTAssertEqual(replaceEffects.replies(), [ReplyRecord(id: b1, ticket: t1, reply: .close)])
            XCTAssertEqual(replaceEffects.cancelledAlarms(kind: .answer), [b1AnswerAlarm])
            XCTAssertTrue(replaceEffects.linkEffects(for: b1).contains { $0.effect == .close })
            XCTAssertEqual(driver.machine.state.staged?.id, b2)

            // Late answer timer and late created/answerReady for B1 have zero effect.
            XCTAssertTrue(driver.sendRaw(.fired(epoch: epoch, b1AnswerAlarm), at: b1AnswerAlarm.dueMs).isEmpty)
            XCTAssertTrue(driver.sendRaw(.link(epoch: epoch, id: b1, .created(.success(()))), at: b1AnswerAlarm.dueMs + 1).isEmpty)
            XCTAssertEqual(driver.machine.state.staged?.id, b2)
        }

        // Case C: A verified staged B (even after a transient verification dip) is NEVER replaced -> returns .busy.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 3_000)
            let b1 = stageVerifiedB(in: &driver, baseMs: 3_200)
            XCTAssertTrue(driver.machine.state.staged!.isVerified)

            // While verified -> .busy.
            let b2 = driver.uuids.next()
            let t2 = driver.uuids.next()
            let busyVerified = driver.sendRaw(
                .offer(id: b2, ticket: t2, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 3_260
            )
            XCTAssertEqual(busyVerified.replies(), [ReplyRecord(id: b2, ticket: t2, reply: .busy)])
            XCTAssertEqual(driver.machine.state.staged?.id, b1)
            XCTAssertEqual(driver.machine.state.active?.id, aID)

            // Even after a transient verification loss on B1 (already verified once!) -> still .busy!
            driver.sendRaw(
                .link(epoch: epoch, id: b1, .transport(iceConnected: false, dtlsConnected: true, selected: nil)),
                at: 3_270
            )
            let b3 = driver.uuids.next()
            let t3 = driver.uuids.next()
            let busyEverVerified = driver.sendRaw(
                .offer(id: b3, ticket: t3, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 3_280
            )
            XCTAssertEqual(busyEverVerified.replies(), [ReplyRecord(id: b3, ticket: t3, reply: .busy)])
            XCTAssertEqual(driver.machine.state.staged?.id, b1)
        }

        // Case D: An unverified staged B that has already received audio (rx > 0) is NEVER replaced -> returns .busy.
        do {
            var driver = makeBootedReceiver(startMs: 4_000)
            let epoch = driver.machine.state.epoch
            let b1 = driver.uuids.next()
            let t1 = driver.uuids.next()
            driver.sendRaw(
                .offer(id: b1, ticket: t1, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 4_020
            )
            driver.sendRaw(.link(epoch: epoch, id: b1, .created(.success(()))), at: 4_030)
            driver.sendRaw(
                .link(epoch: epoch, id: b1, .answerReady(ticket: t1, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
                at: 4_040
            )
            driver.sendRaw(.replied(id: b1, ticket: t1, .success(())), at: 4_045)
            // Packet arrives before verification -> rx becomes 1.
            driver.sendRaw(.link(epoch: epoch, id: b1, .packets(1)), at: 4_050)
            XCTAssertEqual(driver.machine.state.staged?.rx, 1)
            XCTAssertFalse(driver.machine.state.staged!.isVerified)

            let b2 = driver.uuids.next()
            let t2 = driver.uuids.next()
            let busyWithAudio = driver.sendRaw(
                .offer(id: b2, ticket: t2, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 4_100
            )
            XCTAssertEqual(busyWithAudio.replies(), [ReplyRecord(id: b2, ticket: t2, reply: .busy)])
            XCTAssertEqual(driver.machine.state.staged?.id, b1)
        }
    }

    // MARK: - CaptureState.recovering treated like starting (known pause) via CaptureStateWireName

    func testCaptureStateRecoveringTreatedAsKnownPauseAndWireNamePartitionComplete() {
        // Verify machine wire-name classification partitions ControlCodec's CaptureStateWireName.allNames completely.
        XCTAssertTrue(CaptureStateWireName.knownPauseNames.isDisjoint(with: CaptureStateWireName.terminalNames))
        XCTAssertFalse(CaptureStateWireName.knownPauseNames.contains(CaptureStateWireName.runningName))
        XCTAssertFalse(CaptureStateWireName.terminalNames.contains(CaptureStateWireName.runningName))
        XCTAssertEqual(
            CaptureStateWireName.knownPauseNames
                .union(CaptureStateWireName.terminalNames)
                .union([CaptureStateWireName.runningName]),
            CaptureStateWireName.allNames
        )
        XCTAssertTrue(CaptureStateWireName.isKnownPause("recovering"))

        // Case A: Active receiving A enters "recovering" -> silences route, cancels audio, enters .paused,
        // stays selected; returning to "running" enters .verifying with 1500 ms audio deadline and re-routes on RTP.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

            let pauseEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
                at: 1_200
            )
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertEqual(pauseEffects.routes(), [RouteChange(from: aID, to: nil)])
            XCTAssertNil(driver.machine.state.alarm(kind: .audio, link: aID))
            XCTAssertNotNil(driver.machine.state.alarm(kind: .sender, link: aID))

            let resumeEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "running", muted: false, muteRev: 0))),
                at: 1_500
            )
            XCTAssertEqual(driver.machine.state.active?.phase, .verifying)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertEqual(resumeEffects.armedAlarms(kind: .audio).first?.dueMs, 1_500 + Timing.receiverAudioDeadlineMs)

            let rtpEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: 1_550)
            XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
            XCTAssertEqual(driver.machine.routedLinkID, aID)
            XCTAssertEqual(rtpEffects.routes(), [RouteChange(from: nil, to: aID)])
        }

        // Case B: Stalled A receiving "recovering" cancels .drop and enters .paused.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 2_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
            XCTAssertNotNil(driver.machine.state.alarm(kind: .drop, link: aID))

            let recoverPause = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
                at: audioAlarm.dueMs + 200
            )
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.alarm(kind: .drop, link: aID))
            XCTAssertEqual(recoverPause.cancelledAlarms(kind: .drop).count, 1)
        }

        // Case C: Staged B reporting "recovering" with no A is selected paused (silent).
        do {
            var driver = makeBootedReceiver(startMs: 3_000)
            let epoch = driver.machine.state.epoch
            let bID = stageVerifiedB(in: &driver, baseMs: 3_050)
            driver.sendRaw(.output(token: driver.machine.state.outputToken, .running), at: 3_095)

            let bPause = driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
                at: 3_100
            )
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertTrue(bPause.sentControls(for: bID).contains {
                if case .health(_, _, _, selected: true, output: true) = $0 { return true }
                return false
            })
        }
    }

    // MARK: - Late control never silences the Mac

    func testLateControlOnVerifiedRunningMarksDelayedWithoutSilencingOrArmingDrop() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
        XCTAssertFalse(driver.machine.isControlDelayed)

        // Keep audio flowing past the 3000 ms sender deadline (lastSnapshot was at 1080 -> due at 4080).
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 2_200)
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 3_400)
        let audioBefore = driver.machine.state.alarm(kind: .audio, link: aID)!
        let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!

        // Sender deadline (3000 ms) expires while A is verified and running:
        // marks control delayed (impaired connection), does NOT detach route, does NOT clear selection, does NOT arm drop.
        let delayEffects = driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
        XCTAssertTrue(driver.machine.isControlDelayed)
        XCTAssertTrue(driver.machine.controlDelayedLinks.contains(aID))
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(driver.machine.state.active?.chosen, true)
        XCTAssertTrue(delayEffects.routes().isEmpty)
        XCTAssertNil(driver.machine.state.alarm(kind: .drop, link: aID))
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioBefore)
        XCTAssertNotNil(driver.machine.state.message)
        XCTAssertTrue(delayEffects.contains {
            if case let .notify(msg) = $0 { return msg.localizedCaseInsensitiveContains("impaired") }
            return false
        })

        // Audio packets arriving long after 3000 ms snapshot age continue routing and extending .audio deadline!
        let audioEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(30)), at: senderAlarm.dueMs + 500)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(audioEffects.armedAlarms(kind: .audio).first?.dueMs, senderAlarm.dueMs + 500 + Timing.receiverAudioDeadlineMs)
        XCTAssertTrue(driver.machine.isControlDelayed)

        // Periodic health still reports selected=true (follows the real route).
        let healthAlarm = driver.machine.state.alarm(kind: .health, link: aID)!
        let tickEffects = driver.sendRaw(.fired(epoch: epoch, healthAlarm), at: senderAlarm.dueMs + 600)
        XCTAssertTrue(tickEffects.sentControls(for: aID).contains {
            if case .health(_, _, rx: 30, selected: true, output: true) = $0 { return true }
            return false
        })

        // Next verified snapshot clears controlDelayed and impaired message, and rearms .sender (3000 ms).
        let snapTime = senderAlarm.dueMs + 800
        let snapEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))),
            at: snapTime
        )
        XCTAssertFalse(driver.machine.isControlDelayed)
        XCTAssertTrue(driver.machine.controlDelayedLinks.isEmpty)
        XCTAssertNil(driver.machine.state.message)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(snapEffects.armedAlarms(kind: .sender).first?.dueMs, snapTime + Timing.receiverSenderDeadlineMs)
    }

    func testMissingAudioStillSilencesClearsSelectionAndArmsDrop() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // First mark control delayed so we verify missing audio STILL silences even while control is already delayed.
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 2_200)
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 3_400)
        let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
        XCTAssertTrue(driver.machine.isControlDelayed)
        XCTAssertEqual(driver.machine.routedLinkID, aID)

        // Missing audio (1500 ms) expires -> silences route, clears selection, notifies, sends selected=false, arms drop!
        let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
        let stallEffects = driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
        XCTAssertEqual(driver.machine.state.active?.chosen, false)
        XCTAssertEqual(stallEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertEqual(stallEffects.armedAlarms(kind: .drop).first?.dueMs, audioAlarm.dueMs + Timing.receiverDropTimeoutMs)
        XCTAssertEqual(driver.machine.state.message, "Missing audio from iPad")
        XCTAssertTrue(stallEffects.sentControls(for: aID).contains {
            if case .health(_, _, rx: 20, selected: false, output: true) = $0 { return true }
            return false
        })
    }

    func testAfterBlackoutOldLinkRoutesOnAdvancingAudioWithoutWaitingForSnapshot() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // Blackout starts: missing audio fires at 2590 -> stalled, silent, drop armed, selected=false.
        let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
        let dropAlarm = driver.machine.state.alarm(kind: .drop, link: aID)!
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(driver.machine.state.active?.phase, .stalled)

        // Sender deadline fires at 4080 during blackout -> marks controlDelayed, preserves existing audio-stall & single drop.
        let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
        XCTAssertTrue(driver.machine.isControlDelayed)
        XCTAssertEqual(driver.machine.state.alarm(kind: .drop, link: aID), dropAlarm)
        XCTAssertEqual(driver.machine.state.message, "Missing audio from iPad")

        // 10 seconds after blackout start (t=11_500), NO new snapshot has arrived yet.
        // Same rx (1 == baseline) does NOT route.
        let noAdvance = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(1)), at: 11_480)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertTrue(noAdvance.routes().isEmpty)

        // Audio advances beyond baseline (rx=2 > 1) on verified old link A -> routes IMMEDIATELY without waiting for snapshot!
        let resumeEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(2)), at: 11_500)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(driver.machine.state.active?.chosen, true)
        XCTAssertNil(driver.machine.state.alarm(kind: .drop, link: aID))
        XCTAssertEqual(resumeEffects.routes(), [RouteChange(from: nil, to: aID)])
        XCTAssertEqual(resumeEffects.armedAlarms(kind: .audio).first?.dueMs, 11_500 + Timing.receiverAudioDeadlineMs)
        XCTAssertTrue(resumeEffects.sentControls(for: aID).contains {
            if case .health(_, _, rx: 2, selected: true, output: true) = $0 { return true }
            return false
        })
        // Control channel is still marked delayed (impaired connection) until the next snapshot arrives!
        XCTAssertTrue(driver.machine.isControlDelayed)
        XCTAssertTrue(driver.machine.state.message?.localizedCaseInsensitiveContains("impaired") == true)

        // Next snapshot arrives at t=13_000 -> clears controlDelayed and impaired message, rearms .sender!
        let snapEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))),
            at: 13_000
        )
        XCTAssertFalse(driver.machine.isControlDelayed)
        XCTAssertNil(driver.machine.state.message)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(snapEffects.armedAlarms(kind: .sender).first?.dueMs, 13_000 + Timing.receiverSenderDeadlineMs)
    }

    func testKnownPauseVerificationLossRevocationAndSleepKeepExistingRules() {
        // 1. Known pause: .sender expiry STILL stalls, clears selection, and arms .drop.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "interrupted", muted: false, muteRev: 0))), at: 1_200)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.alarm(kind: .audio, link: aID))

            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            let stallEffects = driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
            XCTAssertEqual(driver.machine.state.active?.chosen, false)
            XCTAssertNotNil(driver.machine.state.alarm(kind: .drop, link: aID))
            XCTAssertEqual(driver.machine.state.message, "Missing control from iPad")
            XCTAssertTrue(stallEffects.sentControls(for: aID).contains {
                if case .health(_, _, _, selected: false, _) = $0 { return true }
                return false
            })
        }

        // 2. Loss of verification while control delayed: detaches route immediately, clears selection,
        //    and .audio still stalls & arms .drop if verification does not return.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 2_000)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 3_200)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 4_400)
            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            XCTAssertTrue(driver.machine.isControlDelayed)
            XCTAssertEqual(driver.machine.routedLinkID, aID)

            let lossEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)),
                at: senderAlarm.dueMs + 100
            )
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertEqual(driver.machine.state.active?.chosen, false)
            XCTAssertEqual(lossEffects.routes(), [RouteChange(from: aID, to: nil)])

            // Packets while unverified do NOT re-route or extend .audio.
            let audioBefore = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(25)), at: senderAlarm.dueMs + 200)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioBefore)
            driver.sendRaw(.fired(epoch: epoch, audioBefore), at: audioBefore.dueMs)
            XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
            XCTAssertNotNil(driver.machine.state.alarm(kind: .drop, link: aID))
        }

        // 3. Revocation while control delayed: closes A immediately with bye("revoked") and clears delayed state.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 3_000)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 4_200)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 5_400)
            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            XCTAssertTrue(driver.machine.isControlDelayed)

            let revEffects = driver.sendRaw(.credential(active: nil), at: senderAlarm.dueMs + 100)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertFalse(driver.machine.isControlDelayed)
            XCTAssertTrue(driver.machine.controlDelayedLinks.isEmpty)
            XCTAssertEqual(revEffects.routes(), [RouteChange(from: aID, to: nil)])
            XCTAssertTrue(revEffects.sentControls(for: aID).contains {
                if case .bye(_, reason: "revoked") = $0 { return true }
                return false
            })
        }

        // 4. Sleep while control delayed: detaches route, closes A with bye("sleep"), stops output, clears delayed state.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 4_000)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 5_200)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 6_400)
            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            XCTAssertTrue(driver.machine.isControlDelayed)

            let sleepEffects = driver.sendRaw(.sleep, at: senderAlarm.dueMs + 100)
            XCTAssertTrue(driver.machine.state.asleep)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertFalse(driver.machine.isControlDelayed)
            XCTAssertTrue(driver.machine.controlDelayedLinks.isEmpty)
            XCTAssertEqual(driver.machine.state.output, .stopped)
            XCTAssertEqual(sleepEffects.routes(), [RouteChange(from: aID, to: nil)])
            XCTAssertTrue(sleepEffects.sentControls(for: aID).contains {
                if case .bye(_, reason: "sleep") = $0 { return true }
                return false
            })
        }
    }

    func testSelectionReportedToIPadFollowsRealRoute() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        func latestPeriodicHealthSelected(at t: UInt64) -> Bool? {
            guard let h = driver.machine.state.alarm(kind: .health, link: aID) else { return nil }
            let eff = driver.sendRaw(.fired(epoch: epoch, h), at: max(t, h.dueMs))
            for ctrl in eff.sentControls(for: aID) {
                if case let .health(_, _, _, selected, _) = ctrl { return selected }
            }
            return nil
        }

        // 1. Receiving (routed) -> selected == true.
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(latestPeriodicHealthSelected(at: 1_600), true)

        // 2. Receiving with control delayed (still routed) -> selected == true.
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 2_500)
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 3_500)
        let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(latestPeriodicHealthSelected(at: senderAlarm.dueMs + 100), true)

        // 3. Audio stall (route detached) -> immediate AND periodic health report selected == false.
        let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
        let stallEffects = driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertTrue(stallEffects.sentControls(for: aID).contains {
            if case .health(_, _, _, selected: false, _) = $0 { return true }
            return false
        })
        XCTAssertEqual(latestPeriodicHealthSelected(at: audioAlarm.dueMs + 600), false)

        // 4. Audio resumes -> route re-attached -> immediate AND periodic health report selected == true.
        let resumeAt = audioAlarm.dueMs + 700
        let resumeEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(21)), at: resumeAt)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertTrue(resumeEffects.sentControls(for: aID).contains {
            if case .health(_, _, _, selected: true, _) = $0 { return true }
            return false
        })
        XCTAssertEqual(latestPeriodicHealthSelected(at: resumeAt + 600), true)

        // 5. Known pause -> selected == true; resuming to running (.verifying, unrouted) -> selected == false until audio routes!
        let pauseAt = resumeAt + 700
        driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "recovering", muted: false, muteRev: 0))), at: pauseAt)
        XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(latestPeriodicHealthSelected(at: pauseAt + 600), true)

        let unpauseAt = pauseAt + 700
        let unpauseEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "running", muted: false, muteRev: 0))), at: unpauseAt)
        XCTAssertEqual(driver.machine.state.active?.phase, .verifying)
        XCTAssertNil(driver.machine.routedLinkID)
        // Returning from pause must publish selected=false immediately on the running snapshot itself.
        XCTAssertTrue(
            unpauseEffects.sentControls(for: aID).contains {
                if case .health(_, _, _, selected: false, _) = $0 { return true }
                return false
            },
            "Running snapshot returning from pause must immediately emit health(selected: false)"
        )
        XCTAssertEqual(latestPeriodicHealthSelected(at: unpauseAt + 600), false)

        let rerouteEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(22)), at: unpauseAt + 700)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertTrue(rerouteEffects.sentControls(for: aID).contains {
            if case .health(_, _, _, selected: true, _) = $0 { return true }
            return false
        })
    }

    // MARK: - Delayed-control link losing verification + unverified pause keeps drop expiry

    func testDelayedControlVerificationLossAndUnverifiedPauseArmsSingleDrop() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // 1. Keep audio alive until .sender expires -> late-control handling marks control delayed & consumes .sender.
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 2_200)
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 3_400)
        let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
        XCTAssertTrue(driver.machine.isControlDelayed)
        XCTAssertNil(driver.machine.state.alarm(kind: .sender, link: aID))
        XCTAssertNotNil(driver.machine.state.alarm(kind: .audio, link: aID))

        // 2. Lose verification -> route detaches, .audio still armed.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)),
            at: senderAlarm.dueMs + 100
        )
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(driver.machine.state.active?.chosen, false)

        // 3. Unverified `recovering` (known pause) snapshot arrives -> cancels .audio; MUST stall & arm single 60 s .drop!
        let pauseAt = senderAlarm.dueMs + 200
        let pauseEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
            at: pauseAt
        )
        XCTAssertEqual(driver.machine.state.active?.phase, .stalled, "Delayed link with no remaining watchdog must enter .stalled")
        XCTAssertEqual(driver.machine.state.active?.chosen, false)
        XCTAssertNil(driver.machine.routedLinkID)
        guard let dropAlarm = driver.machine.state.alarm(kind: .drop, link: aID) else {
            return XCTFail("Must arm 60 s .drop deadline so A cannot occupy slot A forever")
        }
        XCTAssertEqual(dropAlarm.dueMs, pauseAt + Timing.receiverDropTimeoutMs)
        XCTAssertEqual(pauseEffects.armedAlarms(kind: .drop), [dropAlarm])

        // 4. Re-verification alone (without a fresh verified pause snapshot) must NOT cancel .drop!
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
            at: pauseAt + 200
        )
        XCTAssertEqual(driver.machine.state.active?.phase, .stalled)
        XCTAssertEqual(driver.machine.state.alarm(kind: .drop, link: aID), dropAlarm)

        // 5. Stage a verified paused B; when A's .drop expires, A is removed and verified paused B promotes!
        let bID = stageVerifiedB(in: &driver, baseMs: dropAlarm.dueMs - 1_000)
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
            at: dropAlarm.dueMs - 500
        )
        XCTAssertEqual(driver.machine.state.staged?.id, bID)

        let dropEffects = driver.sendRaw(.fired(epoch: epoch, dropAlarm), at: dropAlarm.dueMs)
        XCTAssertTrue(dropEffects.linkEffects(for: aID).contains { $0.effect == .close })
        XCTAssertEqual(driver.machine.state.active?.id, bID)
        XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        XCTAssertNil(driver.machine.state.staged)
    }

    // MARK: - Receiver .pathChanged immediately gates both links and blocks stale evidence

    func testPathChangedImmediatelyInvalidatesBothLinksDetachesRouteAndBlocksStaleEvidence() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
        let bID = stageVerifiedB(in: &driver, baseMs: 1_200)
        driver.sendRaw(.link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0))), at: 1_250)
        XCTAssertTrue(driver.machine.state.active?.isVerified == true)
        XCTAssertTrue(driver.machine.state.staged?.isVerified == true)

        let aAudioBefore = driver.machine.state.alarm(kind: .audio, link: aID)!
        let aSenderBefore = driver.machine.state.alarm(kind: .sender, link: aID)!
        let bVerifyBefore = driver.machine.state.alarm(kind: .verify, link: bID)!

        // 1. .pathChanged must IMMEDIATELY invalidate selected-pair evidence on BOTH A and B,
        //    detach route, clear selection, publish unselected health, reset baselines, and preserve deadlines!
        let pathEffects = driver.sendRaw(.pathChanged, at: 1_300)
        XCTAssertNil(driver.machine.routedLinkID, "Route must detach immediately on .pathChanged")
        XCTAssertEqual(pathEffects.routes(), [RouteChange(from: aID, to: nil)])
        XCTAssertNil(driver.machine.state.active?.selected)
        XCTAssertFalse(driver.machine.state.active?.isVerified ?? true)
        XCTAssertEqual(driver.machine.state.active?.chosen, false)
        XCTAssertEqual(driver.machine.state.active?.phase, .verifying)
        XCTAssertNil(driver.machine.state.staged?.selected)
        XCTAssertFalse(driver.machine.state.staged?.isVerified ?? true)
        XCTAssertTrue(
            pathEffects.sentControls(for: aID).contains {
                if case .health(_, _, _, selected: false, _) = $0 { return true }
                return false
            },
            "Must immediately publish unselected health on A on .pathChanged"
        )
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), aAudioBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .sender, link: aID), aSenderBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .verify, link: bID), bVerifyBefore)

        // 2. Packets during outstanding listener refresh must NOT route A or promote staged B!
        let duringRefreshA = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(5)), at: 1_350)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertTrue(duringRefreshA.routes().isEmpty)
        let duringRefreshB = driver.sendRaw(.link(epoch: epoch, id: bID, .packets(5)), at: 1_360)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertEqual(driver.machine.state.staged?.id, bID)
        XCTAssertTrue(duringRefreshB.routes().isEmpty)

        // 3. Listener refresh succeeds with the SAME local address and interface: stale evidence MUST remain cleared!
        let token = driver.machine.state.listenerToken
        driver.sendRaw(
            .listener(
                token: token,
                .listening(
                    address: TestFixtures.receiverBoundary.localAddress,
                    index: TestFixtures.receiverBoundary.localInterfaceIndex,
                    port: Timing.defaultPort
                ),
                invalidLinks: []
            ),
            at: 1_400
        )
        XCTAssertNil(driver.machine.state.active?.selected)
        XCTAssertNil(driver.machine.state.staged?.selected)
        driver.sendRaw(.link(epoch: epoch, id: aID, .packets(6)), at: 1_450)
        XCTAssertNil(driver.machine.routedLinkID, "Same-address listener refresh must not restore routing without fresh transport evidence")

        // 4. Fresh positive transport evidence followed by advancing RTP routes again cleanly!
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
            at: 1_500
        )
        XCTAssertNil(driver.machine.routedLinkID, "Must wait for fresh post-verification progress")
        let rerouteEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(7)), at: 1_550)
        XCTAssertEqual(driver.machine.routedLinkID, aID)
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertEqual(rerouteEffects.routes(), [RouteChange(from: nil, to: aID)])
    }

    // MARK: - Staged paused B must not promote on stale pause proof after verification loss

    func testStagedPausedBDoesNotPromoteOnStalePauseEvidenceAfterVerificationLoss() {
        // Case A: Scenario — staged paused B loses verification via .pathChanged,
        // re-verifies, and A closes within 3 s of B's pre-change snapshot. B must NOT promote until
        // a fresh verified pause snapshot arrives.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 1_200)
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: 1_250
            )
            XCTAssertEqual(driver.machine.state.active?.id, aID)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.phase, .paused)

            // Path change invalidates verification AND paused-selection proof on both A and B.
            driver.sendRaw(.pathChanged, at: 1_300)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertEqual(driver.machine.state.staged?.phase, .verifying)

            // Re-verify B without sending a fresh pause snapshot.
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                at: 1_400
            )
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.phase, .verifying)

            // Close A within 3 s of B's pre-change snapshot (t=1500 vs t=1250 = 250 ms < 3000 ms).
            // B MUST NOT become selected without fresh pause evidence!
            let closeAEffects = driver.sendRaw(.link(epoch: epoch, id: aID, .closed(.timeout)), at: 1_500)
            XCTAssertNil(
                driver.machine.state.active,
                "Staged B must not promote using a pre-pathChanged pause snapshot"
            )
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.phase, .verifying)
            XCTAssertEqual(driver.machine.state.staged?.chosen, false)
            XCTAssertNotNil(driver.machine.state.alarm(kind: .verify, link: bID))
            XCTAssertFalse(
                closeAEffects.sentControls(for: bID).contains {
                    if case .health(_, _, _, selected: true, _) = $0 { return true }
                    return false
                },
                "Must not advertise B as selected without fresh verified pause proof"
            )

            // A new verified pause snapshot after re-verification promotes B cleanly.
            let freshPauseEffects = driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 2, ack: 1, capture: "interrupted", muted: false, muteRev: 0))),
                at: 1_600
            )
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertTrue(
                freshPauseEffects.sentControls(for: bID).contains {
                    if case .health(_, _, _, selected: true, _) = $0 { return true }
                    return false
                }
            )
        }

        // Case B: Direct transport verification loss on staged paused B, reverify B, close A within 3 s.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 2_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 2_200)
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
                at: 2_250
            )
            XCTAssertEqual(driver.machine.state.staged?.phase, .paused)

            driver.sendRaw(
                .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)),
                at: 2_300
            )
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                at: 2_400
            )
            driver.sendRaw(.link(epoch: epoch, id: aID, .closed(.timeout)), at: 2_500)
            XCTAssertNil(
                driver.machine.state.active,
                "Staged B must not promote using a pause snapshot from before transport verification loss"
            )
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.phase, .verifying)

            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 2, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
                at: 2_600
            )
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        }

        // Case C: Pause snapshot received while B is UNVERIFIED after .pathChanged does not count as
        // verified pause proof once B re-verifies and A closes.
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 3_000)
            let bID = stageVerifiedB(in: &driver, baseMs: 3_200)

            driver.sendRaw(.pathChanged, at: 3_300)
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "needsForeground", muted: false, muteRev: 0))),
                at: 3_350
            )
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                at: 3_400
            )
            driver.sendRaw(.link(epoch: epoch, id: aID, .closed(.timeout)), at: 3_500)
            XCTAssertNil(
                driver.machine.state.active,
                "Pause snapshot received while unverified must not promote B after re-verification"
            )
            XCTAssertEqual(driver.machine.state.staged?.id, bID)

            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.state(seq: 2, ack: 1, capture: "needsForeground", muted: false, muteRev: 0))),
                at: 3_600
            )
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        }

        // Case D: late-control handling preserved — running-audio recovery after .pathChanged + re-verification
        // routes immediately on advancing RTP without waiting for a new snapshot (even if control is delayed).
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 4_000)
            // Keep audio advancing past the 3000 ms sender deadline so control becomes delayed.
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(10)), at: 5_200)
            driver.sendRaw(.link(epoch: epoch, id: aID, .packets(20)), at: 6_400)
            let senderAlarm = driver.machine.state.alarm(kind: .sender, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, senderAlarm), at: senderAlarm.dueMs)
            XCTAssertTrue(driver.machine.isControlDelayed)
            XCTAssertEqual(driver.machine.routedLinkID, aID)

            // Path change detaches route and clears verification while keeping running capture state.
            driver.sendRaw(.pathChanged, at: senderAlarm.dueMs + 100)
            XCTAssertNil(driver.machine.routedLinkID)

            // Re-verify A and send advancing RTP with NO new snapshot -> routes immediately !
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
                at: senderAlarm.dueMs + 200
            )
            XCTAssertNil(driver.machine.routedLinkID)
            let reroute = driver.sendRaw(.link(epoch: epoch, id: aID, .packets(21)), at: senderAlarm.dueMs + 250)
            XCTAssertEqual(driver.machine.routedLinkID, aID)
            XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
            XCTAssertEqual(driver.machine.state.active?.chosen, true)
            XCTAssertEqual(reroute.routes(), [RouteChange(from: nil, to: aID)])
            XCTAssertTrue(driver.machine.isControlDelayed)
        }
    }

    // MARK: - Returning from pause immediately publishes selected=false

    func testReturningFromPauseImmediatelyPublishesUnselectedHealthWithoutChangingSchedule() {
        var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)

        // Enter verified pause -> selected == true.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "recovering", muted: false, muteRev: 0))),
            at: 1_200
        )
        XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        XCTAssertEqual(driver.machine.state.active?.chosen, true)
        let healthAlarmBefore = driver.machine.state.alarm(kind: .health, link: aID)!

        // Return to running -> MUST immediately emit health(selected: false) in this exact step
        // while leaving the periodic .health schedule untouched!
        let resumeEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.state(seq: 3, ack: 1, capture: "running", muted: false, muteRev: 0))),
            at: 1_350
        )
        XCTAssertEqual(driver.machine.state.active?.phase, .verifying)
        XCTAssertEqual(driver.machine.state.active?.chosen, false)
        XCTAssertTrue(
            resumeEffects.sentControls(for: aID).contains {
                if case .health(_, _, _, selected: false, _) = $0 { return true }
                return false
            },
            "Returning from pause must immediately emit health with selected: false on the running snapshot itself"
        )
        XCTAssertEqual(
            driver.machine.state.alarm(kind: .health, link: aID),
            healthAlarmBefore,
            "Immediate unselected health must leave periodic .health schedule intact"
        )
    }

    // MARK: - Explorer Discovery: Out-of-order control/packets before channelOpen cannot promote unmonitored link

    func testExplorerDiscovery_ControlAndPacketsBeforeChannelOpenDoNotPromoteUnmonitoredLink() {
        var driver = makeBootedReceiver(startMs: 1_000)
        let epoch = driver.machine.state.epoch
        let bID = driver.uuids.next()
        let ticket = driver.uuids.next()

        driver.sendRaw(
            .offer(
                id: bID,
                ticket: ticket,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: driver.uuids.next(),
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: 1_020
        )
        driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))),
            at: 1_040
        )
        driver.sendRaw(.output(token: driver.machine.state.outputToken, .running), at: 1_050)
        driver.sendRaw(.replied(id: bID, ticket: ticket, .success(())), at: 1_055)
        // Transport verifies BEFORE channelOpen arrives!
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)),
            at: 1_060
        )
        XCTAssertEqual(driver.machine.state.staged?.id, bID)
        XCTAssertEqual(driver.machine.state.staged?.monitoring, false)
        XCTAssertNotNil(driver.machine.state.alarm(kind: .verify, link: bID))

        // Out-of-order pause snapshot before channelOpen must be ignored (must NOT promote to active A with zero alarms!).
        let earlyPause = driver.sendRaw(
            .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 0, capture: "needsForeground", muted: false, muteRev: 0))),
            at: 1_070
        )
        XCTAssertTrue(earlyPause.isEmpty)
        XCTAssertNil(driver.machine.state.active)
        XCTAssertEqual(driver.machine.state.staged?.id, bID)
        XCTAssertNotNil(driver.machine.state.alarm(kind: .verify, link: bID))

        // Out-of-order packets before channelOpen must update baseline only, never route or promote!
        let earlyPackets = driver.sendRaw(.link(epoch: epoch, id: bID, .packets(5)), at: 1_080)
        XCTAssertTrue(earlyPackets.routes().isEmpty)
        XCTAssertNil(driver.machine.routedLinkID)
        XCTAssertNil(driver.machine.state.active)

        // Once channelOpen arrives, monitoring begins cleanly and subsequent pause/audio promotes with watchdogs armed.
        driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 1_090)
        XCTAssertEqual(driver.machine.state.staged?.monitoring, true)
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .control(.state(seq: 1, ack: 1, capture: "needsForeground", muted: false, muteRev: 0))),
            at: 1_100
        )
        XCTAssertEqual(driver.machine.state.active?.id, bID)
        XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        XCTAssertNotNil(driver.machine.state.alarm(kind: .sender, link: bID))
    }

    // MARK: - Link-scoped recheckBoundary after pathChanged (surviving created links only)

    func testReceiverPathChangedEmitsRecheckBoundaryOnlyForSurvivingCreatedLinks() {
        // 1. Idle (or after rejected offer): zero recheckBoundary.
        do {
            var driver = MachineDriver(ReceiverMachine(), startMs: 1_000)
            driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_000)
            driver.sendRaw(.boot(Timing.defaultPort), at: 1_000)
            let lTok = driver.machine.state.listenerToken
            driver.sendRaw(
                .listener(
                    token: lTok,
                    .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: Timing.defaultPort),
                    invalidLinks: []
                ),
                at: 1_010
            )
            // Rejected offer (wrong revision) -> must never get recheckBoundary!
            let rejectedID = driver.uuids.next()
            let rejectedTicket = driver.uuids.next()
            let rejEff = driver.sendRaw(
                .offer(id: rejectedID, ticket: rejectedTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision2, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 1_020
            )
            XCTAssertEqual(rejEff, [.reply(id: rejectedID, ticket: rejectedTicket, .notRecognised)])

            let pathEff = driver.sendRaw(.pathChanged, at: 1_030)
            XCTAssertTrue(pathEff.linkEffects().filter { $0.effect == .recheckBoundary }.isEmpty)
        }

        // 2. Active A + staged B before .created(.success): ONLY A gets recheckBoundary (after route detach & unselected health)!
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let bID = driver.uuids.next()
            let bTicket = driver.uuids.next()
            driver.sendRaw(
                .offer(id: bID, ticket: bTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 1_200
            )

            let effBeforeCreate = driver.sendRaw(.pathChanged, at: 1_210)
            let routeDetachIdx = effBeforeCreate.firstIndex(of: .route(from: aID, to: nil))
            let aRecheckIdx = effBeforeCreate.firstIndex(of: .link(epoch: epoch, id: aID, .recheckBoundary))
            XCTAssertNotNil(routeDetachIdx)
            XCTAssertNotNil(aRecheckIdx)
            XCTAssertLessThan(routeDetachIdx!, aRecheckIdx!)
            XCTAssertEqual(effBeforeCreate.linkEffects().filter { $0.effect == .recheckBoundary }.map(\.id), [aID])

            // After B completes .created(.success): BOTH A and B get recheckBoundary!
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_220)
            let effAfterCreate = driver.sendRaw(.pathChanged, at: 1_230)
            XCTAssertEqual(effAfterCreate.linkEffects().filter { $0.effect == .recheckBoundary }.map(\.id), [aID, bID])

            // After sleep: pathChanged is ignored -> zero recheckBoundary!
            driver.sendRaw(.sleep, at: 1_240)
            XCTAssertTrue(driver.sendRaw(.pathChanged, at: 1_250).isEmpty)
        }
    }

    // MARK: - Explicit BlackHole Presence Event (Idle, Sleep/Wake, Return to Idle, Active)

    func testBlackHolePresenceIdleSleepWakeReturnToIdleAndActiveRetry() {
        // 1. Idle presence before any link: updates output state without manufacturing .output completions or arming retry!
        do {
            var driver = MachineDriver(ReceiverMachine(), startMs: 1_000)
            driver.sendRaw(.boot(Timing.defaultPort), at: 1_000)
            let tokenBefore = driver.machine.state.outputToken
            XCTAssertEqual(driver.machine.state.output, .stopped)
            XCTAssertNil(driver.machine.state.blackHolePresent)

            let missingEff = driver.sendRaw(.blackHolePresent(false), at: 1_010)
            XCTAssertTrue(missingEff.isEmpty)
            XCTAssertEqual(driver.machine.state.blackHolePresent, false)
            XCTAssertEqual(driver.machine.state.output, .deviceMissing)
            XCTAssertEqual(driver.machine.state.outputToken, tokenBefore)
            XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

            let presentEff = driver.sendRaw(.blackHolePresent(true), at: 1_020)
            XCTAssertTrue(presentEff.isEmpty)
            XCTAssertEqual(driver.machine.state.blackHolePresent, true)
            XCTAssertEqual(driver.machine.state.output, .stopped)
            XCTAssertEqual(driver.machine.state.outputToken, tokenBefore)
            XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))
        }

        // 2. Disappearance observed while asleep -> stays .stopped while asleep, becomes .deviceMissing immediately on wake!
        do {
            var driver = MachineDriver(ReceiverMachine(), startMs: 1_000)
            driver.sendRaw(.boot(Timing.defaultPort), at: 1_000)
            driver.sendRaw(.blackHolePresent(true), at: 1_010)
            driver.sendRaw(.sleep, at: 1_020)
            XCTAssertEqual(driver.machine.state.output, .stopped)

            let duringSleep = driver.sendRaw(.blackHolePresent(false), at: 1_030)
            XCTAssertTrue(duringSleep.isEmpty)
            XCTAssertEqual(driver.machine.state.blackHolePresent, false)
            XCTAssertEqual(driver.machine.state.output, .stopped, "Output stays .stopped while asleep")

            _ = driver.sendRaw(.wake, at: 2_000)
            XCTAssertFalse(driver.machine.state.asleep)
            XCTAssertEqual(driver.machine.state.output, .deviceMissing, "Wake must reflect missing BlackHole")
            XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

            // Resampling after wake with device present clears .deviceMissing -> .stopped!
            XCTAssertTrue(driver.sendRaw(.blackHolePresent(true), at: 2_050).isEmpty)
            XCTAssertEqual(driver.machine.state.output, .stopped)
        }

        // 3. Disappearance during sleep with NO sleep-time event -> post-wake resample reports missing!
        do {
            var driver = MachineDriver(ReceiverMachine(), startMs: 1_000)
            driver.sendRaw(.boot(Timing.defaultPort), at: 1_000)
            driver.sendRaw(.sleep, at: 1_010)
            _ = driver.sendRaw(.wake, at: 2_000)
            XCTAssertEqual(driver.machine.state.output, .stopped)

            XCTAssertTrue(driver.sendRaw(.blackHolePresent(false), at: 2_010).isEmpty)
            XCTAssertEqual(driver.machine.state.output, .deviceMissing)
            XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))
        }

        // 4. Return to idle after active link closes preserves .deviceMissing when blackHolePresent == false!
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let outTok = driver.machine.state.outputToken

            // Output reports missing while active -> arms retry; presence(false) recorded.
            driver.sendRaw(.output(token: outTok, .deviceMissing), at: 1_500)
            XCTAssertTrue(driver.sendRaw(.blackHolePresent(false), at: 1_510).isEmpty)
            XCTAssertNotNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

            // Active link closes -> outputStop armed (5 s), retry cancelled.
            let closeEff = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.bye(seq: 2, reason: "stop"))), at: 1_600)
            let stopAlarm = closeEff.armedAlarms(kind: .outputStop).first!
            XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

            // outputStop fires -> stops output unit and retains .deviceMissing in idle!
            let stopEff = driver.sendRaw(.fired(epoch: epoch, stopAlarm), at: stopAlarm.dueMs)
            XCTAssertTrue(stopEff.contains(.output(token: driver.machine.state.outputToken, run: false)))
            XCTAssertEqual(driver.machine.state.output, .deviceMissing)

            // Async .output(token, .stopped) completion from the stop command must NOT clobber idle .deviceMissing!
            let stopAck = driver.sendRaw(.output(token: driver.machine.state.outputToken, .stopped), at: stopAlarm.dueMs + 10)
            XCTAssertTrue(stopAck.isEmpty)
            XCTAssertEqual(driver.machine.state.output, .deviceMissing)
        }

        // 5. Committed link with missing output: blackHolePresent(true) cancels retry and triggers one non-overlapping open!
        do {
            var (driver, _, _) = makeReceivingReceiver(startMs: 1_000)
            let outTok = driver.machine.state.outputToken
            driver.sendRaw(.output(token: outTok, .deviceMissing), at: 1_500)
            XCTAssertNotNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

            let retryEff = driver.sendRaw(.blackHolePresent(true), at: 1_600)
            let newTok = driver.machine.state.outputToken
            XCTAssertEqual(driver.machine.state.output, .starting)
            XCTAssertTrue(retryEff.contains(.output(token: newTok, run: true)))
            XCTAssertNil(driver.machine.state.alarm(kind: .outputRetry, link: nil))

            // Duplicate blackHolePresent(true) while open in flight does NOT overlap!
            XCTAssertTrue(driver.sendRaw(.blackHolePresent(true), at: 1_620).isEmpty)
        }
    }

    // MARK: - Terminal shutdown state & exact-once release multiset on ReceiverMachine

    func testReceiverShutdownReleasesEverythingOnceEvenAfterSleepAndIgnoresAllLaterEvents() {
        // Case A: Dual links (active receiving A + answering staged B with ticket) + pairing active -> exact-once release multiset!
        do {
            var (driver, epoch, aID) = makeReceivingReceiver(startMs: 1_000)
            let bID = driver.uuids.next()
            let bTicket = driver.uuids.next()
            driver.sendRaw(
                .offer(id: bID, ticket: bTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                at: 1_200
            )
            driver.sendRaw(.pairing(true), at: 1_210)
            let oldListenerToken = driver.machine.state.listenerToken
            let oldOutputToken = driver.machine.state.outputToken
            let preAlarms = driver.machine.state.alarms

            let shutEff = driver.sendRaw(.shutdown, at: 1_300)
            XCTAssertTrue(driver.machine.state.isShutdown)
            XCTAssertFalse(driver.machine.state.pairing)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertNil(driver.machine.routedLinkID)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertEqual(driver.machine.state.listener, .stopped)
            XCTAssertEqual(driver.machine.state.output, .stopped)
            XCTAssertEqual(driver.machine.state.epoch, epoch + 1)
            XCTAssertEqual(driver.machine.state.listenerToken, oldListenerToken + 1)
            XCTAssertEqual(driver.machine.state.outputToken, oldOutputToken + 1)

            // Exact-once counts (no duplicate cancels, closes, replies, routes, listener/output stops).
            XCTAssertEqual(shutEff.filter { $0 == .cancelPairing }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .listen(token: oldListenerToken + 1, port: nil) }.count, 1)
            XCTAssertEqual(shutEff.routes(), [RouteChange(from: aID, to: nil)])
            XCTAssertEqual(shutEff.filter { $0 == .link(epoch: epoch, id: aID, .close) }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .link(epoch: epoch, id: bID, .close) }.count, 1)
            XCTAssertEqual(shutEff.sentControls(for: aID).filter { if case .bye(_, reason: "close") = $0 { return true }; return false }.count, 1)
            XCTAssertTrue(shutEff.sentControls(for: bID).isEmpty, "Uncommitted answering B must not emit bye")
            XCTAssertEqual(shutEff.replies(), [ReplyRecord(id: bID, ticket: bTicket, reply: .close)])
            XCTAssertEqual(shutEff.filter { $0 == .output(token: oldOutputToken + 1, run: false) }.count, 1)
            let cancelled = shutEff.compactMap { eff -> Alarm? in
                if case let .cancel(ep, al) = eff, ep == epoch { return al }
                return nil
            }
            XCTAssertEqual(cancelled.count, preAlarms.count)
            XCTAssertEqual(Set(cancelled), preAlarms)
            // Exact total effect count: cancelPairing + listen(nil) + preAlarms + route(a,nil) + bye(a) + close(a) + reply(b) + close(b) + output(false).
            XCTAssertEqual(shutEff.count, preAlarms.count + 8)

            let frozenState = driver.machine.state

            // Repeated shutdown and EVERY later event are completely ignored!
            let laterEvents: [Event] = [
                .shutdown,
                .wake,
                .sleep,
                .boot(Timing.defaultPort),
                .pathChanged,
                .pairing(true),
                .credential(active: TestFixtures.revision2),
                .storeFailed("late"),
                .blackHolePresent(false),
                .deviceReturned,
                .output(token: oldOutputToken + 1, .running),
                .listener(token: oldListenerToken + 1, .listening(address: "100.64.0.2", index: 9, port: Timing.defaultPort), invalidLinks: []),
                .offer(id: driver.uuids.next(), ticket: driver.uuids.next(), peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
                .link(epoch: epoch, id: aID, .packets(99)),
            ]
            for (idx, ev) in laterEvents.enumerated() {
                let eff = driver.sendRaw(ev, at: 1_400 + UInt64(idx) * 10)
                XCTAssertTrue(eff.isEmpty, "Post-shutdown event \(ev) must emit zero effects")
                XCTAssertEqual(driver.machine.state, frozenState, "Post-shutdown event \(ev) must not mutate state")
            }
        }

        // Case B: Answering with a ticket -> shutdown emits exact-once ticket refusal (.close) + close!
        do {
            var driver = MachineDriver(ReceiverMachine(), startMs: 1_000)
            var checker = ReceiverInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.boot(Timing.defaultPort), at: 1_000)
            let lTok = driver.machine.state.listenerToken
            _ = step(.listener(token: lTok, .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: Timing.defaultPort), invalidLinks: []), at: 1_010)
            let bID = driver.uuids.next(), bTicket = driver.uuids.next()
            _ = step(.offer(id: bID, ticket: bTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 1_020)
            let ep = driver.machine.state.epoch
            let preAlarms = driver.machine.state.alarms
            let oldOutTok = driver.machine.state.outputToken

            let shutEff = step(.shutdown, at: 1_030)
            XCTAssertEqual(shutEff.replies(), [ReplyRecord(id: bID, ticket: bTicket, reply: .close)])
            XCTAssertEqual(shutEff.filter { $0 == .link(epoch: ep, id: bID, .close) }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .cancelPairing }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .listen(token: lTok + 1, port: nil) }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .output(token: oldOutTok + 1, run: false) }.count, 1)
            XCTAssertEqual(shutEff.count, preAlarms.count + 5)
        }

        // Case C: Committed answer awaiting write completion (before .replied arrives!) ->
        // shutdown MUST NOT emit a second ticket reply; releases link/alarms/listener/output exactly once!
        do {
            var driver = MachineDriver(ReceiverMachine(), startMs: 1_000)
            var checker = ReceiverInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.boot(Timing.defaultPort), at: 1_000)
            let lTok = driver.machine.state.listenerToken
            _ = step(.listener(token: lTok, .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: Timing.defaultPort), invalidLinks: []), at: 1_010)
            let bID = driver.uuids.next(), bTicket = driver.uuids.next()
            _ = step(.offer(id: bID, ticket: bTicket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP), at: 1_020)
            let ep = driver.machine.state.epoch
            _ = step(.link(epoch: ep, id: bID, .created(.success(()))), at: 1_030)
            let commitEff = step(.link(epoch: ep, id: bID, .answerReady(ticket: bTicket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))), at: 1_040)
            XCTAssertEqual(commitEff.replies(), [ReplyRecord(id: bID, ticket: bTicket, reply: .answer(TestFixtures.answerSDP))])
            XCTAssertEqual(driver.machine.state.staged?.committed, true)
            XCTAssertEqual(driver.machine.state.staged?.ticket, bTicket, "Ticket still awaiting .replied write completion")
            let preAlarms = driver.machine.state.alarms
            let oldOutTok = driver.machine.state.outputToken

            let shutEff = step(.shutdown, at: 1_050)
            XCTAssertTrue(shutEff.replies().isEmpty, "Committed answer awaiting write completion must NOT get a second ticket reply!")
            XCTAssertEqual(shutEff.filter { $0 == .link(epoch: ep, id: bID, .close) }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .cancelPairing }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .listen(token: lTok + 1, port: nil) }.count, 1)
            XCTAssertEqual(shutEff.filter { $0 == .output(token: oldOutTok + 1, run: false) }.count, 1)
            XCTAssertEqual(shutEff.count, preAlarms.count + 4)
        }

        // Case D: Sleep followed by shutdown -> emits ONE definitive fresh-token teardown,
        // strictly advancing outputToken past sleep's token so stopAndWait always accepts it!
        do {
            var (driver, _, _) = makeReceivingReceiver(startMs: 1_000)
            _ = driver.sendRaw(.sleep, at: 1_200)
            let sleepOutputToken = driver.machine.state.outputToken
            let sleepListenerToken = driver.machine.state.listenerToken
            let sleepEpoch = driver.machine.state.epoch

            let shutEff = driver.sendRaw(.shutdown, at: 1_300)
            XCTAssertTrue(driver.machine.state.isShutdown)
            XCTAssertEqual(driver.machine.state.epoch, sleepEpoch + 1)
            XCTAssertEqual(driver.machine.state.listenerToken, sleepListenerToken + 1)
            XCTAssertEqual(driver.machine.state.outputToken, sleepOutputToken + 1)
            XCTAssertEqual(
                shutEff,
                [
                    .cancelPairing,
                    .listen(token: sleepListenerToken + 1, port: nil),
                    .output(token: sleepOutputToken + 1, run: false),
                ]
            )

            // Second shutdown emits nothing!
            XCTAssertTrue(driver.sendRaw(.shutdown, at: 1_400).isEmpty)
            XCTAssertTrue(driver.sendRaw(.wake, at: 1_500).isEmpty)
        }
    }

    // MARK: - Effect.reply stays session-free; rejected offers allocate zero slots/links/alarms

    func testRejectedOffersEmitReplyOnlyWithoutCreatingSlotOrLinkEffects() {
        var (driver, _, aID) = makeReceivingReceiver(startMs: 1_000)
        let activeSession = driver.machine.state.active!.session
        let alarmsBefore = driver.machine.state.alarms

        // 1. Wrong credential revision -> .reply(.notRecognised) only, no slot/link/alarm created.
        let id1 = driver.uuids.next(), t1 = driver.uuids.next()
        let eff1 = driver.sendRaw(
            .offer(id: id1, ticket: t1, peer: TestFixtures.peerID, revision: TestFixtures.revision2, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_100
        )
        XCTAssertEqual(eff1, [.reply(id: id1, ticket: t1, .notRecognised)])
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.active?.id, aID)
        XCTAssertEqual(driver.machine.state.alarms, alarmsBefore)

        // 2. Unavailable boundary -> .reply(.close) only.
        let id2 = driver.uuids.next(), t2 = driver.uuids.next()
        let eff2 = driver.sendRaw(
            .offer(id: id2, ticket: t2, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: LinkBoundary(local: "100.64.99.99", remote: "100.64.0.1", index: 9), sdp: TestFixtures.offerSDP),
            at: 1_110
        )
        XCTAssertEqual(eff2, [.reply(id: id2, ticket: t2, .close)])
        XCTAssertNil(driver.machine.state.staged)

        // 3. Duplicate active session -> .reply(.busy) only.
        let id3 = driver.uuids.next(), t3 = driver.uuids.next()
        let eff3 = driver.sendRaw(
            .offer(id: id3, ticket: t3, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: activeSession, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_120
        )
        XCTAssertEqual(eff3, [.reply(id: id3, ticket: t3, .busy)])
        XCTAssertNil(driver.machine.state.staged)

        // 4. Invalid empty SDP -> .reply(.internalError) only.
        let id4 = driver.uuids.next(), t4 = driver.uuids.next()
        let eff4 = driver.sendRaw(
            .offer(id: id4, ticket: t4, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: Data()),
            at: 1_130
        )
        XCTAssertEqual(eff4, [.reply(id: id4, ticket: t4, .internalError)])
        XCTAssertNil(driver.machine.state.staged)

        // 5. While asleep -> .reply(.close) only.
        _ = driver.sendRaw(.sleep, at: 1_200)
        let id5 = driver.uuids.next(), t5 = driver.uuids.next()
        let eff5 = driver.sendRaw(
            .offer(id: id5, ticket: t5, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: driver.uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP),
            at: 1_210
        )
        XCTAssertEqual(eff5, [.reply(id: id5, ticket: t5, .close)])
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(driver.machine.state.alarms.isEmpty)
    }
}
