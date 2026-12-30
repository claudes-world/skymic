// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class RemoteMuteTests: XCTestCase {

    // MARK: - Helpers

    private func makeConnectedPair(
        startMs: UInt64 = 1_000
    ) -> (
        sender: MachineDriver<SenderMachine>,
        receiver: MachineDriver<ReceiverMachine>,
        senderLinkID: UUID,
        receiverLinkID: UUID,
        epochS: UInt64,
        epochR: UInt64,
        nowMs: UInt64
    ) {
        var sender = MachineDriver(SenderMachine())
        var receiver = MachineDriver(ReceiverMachine())
        var t = startMs

        _ = sender.sendRaw(.credential(active: TestFixtures.revision1), at: t)
        _ = sender.sendRaw(.foreground(true), at: t)
        _ = receiver.sendRaw(.credential(active: TestFixtures.revision1), at: t)
        _ = receiver.sendRaw(.boot(Timing.defaultPort), at: t)
        t += 10
        _ = receiver.sendRaw(
            .listener(
                token: receiver.machine.state.listenerToken,
                .listening(
                    address: TestFixtures.receiverBoundary.localAddress,
                    index: TestFixtures.receiverBoundary.localInterfaceIndex,
                    port: Timing.defaultPort
                ),
                invalidLinks: []
            ),
            at: t
        )

        // Start sender -> permission -> running -> staged link
        _ = sender.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: t)
        let epochS = sender.machine.state.epoch
        t += 10
        _ = sender.sendRaw(.permission(epochS, granted: true), at: t)
        t += 10
        _ = sender.sendRaw(.capture(epochS, .running), at: t)
        let senderLinkID = sender.machine.state.staged!.id
        let sessionID = sender.machine.state.staged!.session

        t += 10
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .opened(.success(TestFixtures.boundary))), at: t)
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .created(.success(()))), at: t)
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .prepared(.success(TestFixtures.offerSDP))), at: t)

        // Receiver accepts offer -> creates -> answerReady -> output running -> verified -> channelOpen
        let receiverLinkID = UUID()
        let ticket = UUID()
        let epochR = receiver.machine.state.epoch
        _ = receiver.sendRaw(
            .offer(
                id: receiverLinkID,
                ticket: ticket,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: sessionID,
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: t
        )
        t += 10
        _ = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .created(.success(()))), at: t)
        _ = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))), at: t)
        _ = receiver.sendRaw(.output(token: receiver.machine.state.outputToken, .running), at: t)
        _ = receiver.sendRaw(.replied(id: receiverLinkID, ticket: ticket, .success(())), at: t)

        // Sender applies answer -> verified -> channelOpen
        t += 10
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .negotiated(.success(TestFixtures.answerSDP))), at: t)
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .applied(.success(()))), at: t)
        t += 10
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: t)
        let sOpenEff = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .channelOpen), at: t)
        let initState = sOpenEff.sentControls(for: senderLinkID).first!

        _ = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)), at: t)
        let rOpenEff = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .channelOpen), at: t)
        let initHealth = rOpenEff.sentControls(for: receiverLinkID).first!

        // Exchange initial state & audio packet so both links become active healthy receiving.
        t += 20
        _ = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .control(initState)), at: t)
        let rPktEff = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .packets(5)), at: t)
        let selectedHealth = rPktEff.sentControls(for: receiverLinkID).last!

        t += 20
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .control(initHealth)), at: t)
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .control(selectedHealth)), at: t)

        XCTAssertTrue(sender.machine.isConnected)
        XCTAssertEqual(sender.machine.state.active?.id, senderLinkID)
        XCTAssertEqual(receiver.machine.state.active?.id, receiverLinkID)
        XCTAssertEqual(receiver.machine.state.active?.phase, .receiving)
        XCTAssertTrue(receiver.machine.canRequestMute)
        XCTAssertEqual(sender.machine.state.muteRevision, 0)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 0)

        return (sender, receiver, senderLinkID, receiverLinkID, epochS, epochR, t)
    }

    /// Mirrors `SenderEffectRunner.handleRemoteMuteRequestLocked`: verifies that `SenderMachine`
    /// validates provenance/dedup and emits `.remoteMuteRequest` WITHOUT mutating `state.muted` or
    /// `state.muteRevision` directly, then routes accepted requests through `.mute(...)` and refused
    /// requests through `.publishStateSnapshot(epoch:linkID:)`.
    private func deliverRemoteMuteViaRunnerOwner(
        on sender: inout MachineDriver<SenderMachine>,
        epoch: UInt64,
        linkID: UUID,
        control: Control,
        at t: UInt64
    ) -> [Effect] {
        let mutedBefore = sender.machine.state.muted
        let revBefore = sender.machine.state.muteRevision
        let machineEff = sender.sendRaw(.link(epoch: epoch, id: linkID, .control(control)), at: t)

        // Core invariant: SenderMachine NEVER mutates muted or muteRevision directly on inbound muteRequest!
        XCTAssertEqual(sender.machine.state.muted, mutedBefore, "SenderMachine must route remote mute via .remoteMuteRequest, never mutate directly")
        XCTAssertEqual(sender.machine.state.muteRevision, revBefore, "SenderMachine must not advance muteRevision directly on inbound muteRequest")

        var combined = machineEff
        for eff in machineEff {
            guard case let .remoteMuteRequest(ep, effLinkID, wantedMuted, observedRev) = eff else { continue }
            guard ep == sender.machine.state.epoch,
                  let active = sender.machine.state.active,
                  active.id == effLinkID,
                  active.revision == sender.machine.state.revision,
                  sender.machine.state.wanted,
                  sender.machine.state.captureStarted
            else { continue }
            if wantedMuted || (observedRev == sender.machine.state.muteRevision && sender.machine.state.capture == .running && sender.machine.state.muted) {
                combined.append(contentsOf: sender.sendRaw(.mute(wantedMuted), at: t))
            } else {
                combined.append(contentsOf: sender.sendRaw(.publishStateSnapshot(epoch: ep, linkID: effLinkID), at: t))
            }
        }
        return combined
    }

    // MARK: - 1. Round-trip Mac Mute & Unmute with Unmodified Real Sender Snapshots

    func testMacRequestMuteConfirmsOnlyOnIPadStateAndUnmutesCleanly() {
        var (sender, receiver, sID, rID, epS, epR, t) = makeConnectedPair()

        // Generate a real earlier in-flight snapshot directly from SenderMachine's periodic `.snapshot` alarm
        // .
        let snapAlarm = sender.machine.state.alarms.first { $0.kind == .snapshot && $0.link == sID }!
        t = snapAlarm.dueMs
        let earlierPeriodicEff = sender.sendRaw(.fired(epoch: epS, snapAlarm), at: t)
        let earlierInFlightState = earlierPeriodicEff.sentControls(for: sID).first!
        if case let .state(_, _, _, muted, rev) = earlierInFlightState {
            XCTAssertFalse(muted)
            XCTAssertEqual(rev, 0)
        } else {
            XCTFail("Expected periodic state snapshot from real SenderMachine")
        }

        // Keep receiver's audio deadline fresh before Mac clicks Mute.
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(20)), at: t)

        // Mac clicks Mute -> sends .muteRequest(id: 1, muted: true, muteRev: 0), stays unmuted until iPad confirms!
        t += 20
        let macEff = receiver.sendRaw(.requestMute(true), at: t)
        XCTAssertEqual(receiver.machine.state.active?.muted, false, "Mac must NOT mutate displayed mute before iPad confirms")
        XCTAssertEqual(receiver.machine.pendingMuteRequest?.requestID, 1)
        XCTAssertEqual(receiver.machine.pendingMuteRequest?.desiredMuted, true)
        XCTAssertEqual(receiver.machine.pendingMuteRequest?.baseMuteRevision, 0)
        XCTAssertTrue(receiver.machine.state.alarms.contains { $0.kind == .muteConfirm && $0.link == rID })

        let muteControl = macEff.sentControls(for: rID).first {
            if case .muteRequest(_, id: 1, muted: true, muteRev: 0) = $0 { return true }
            return false
        }
        XCTAssertNotNil(muteControl)

        // Duplicate tap while already pending `true` does nothing (no second message).
        let dupEff = receiver.sendRaw(.requestMute(true), at: t + 10)
        XCTAssertTrue(dupEff.isEmpty)

        // Deliver the REAL earlier in-flight iPad `state(muted: false, muteRev: 0)` UNCHANGED -> must keep pending active!
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(earlierInFlightState)), at: t)
        XCTAssertNotNil(receiver.machine.pendingMuteRequest, "Earlier in-flight unmuted state must keep pending active")
        XCTAssertNil(receiver.machine.lastMuteError)

        // Deliver Mac's muteRequest to Sender: Sender validates -> emits .remoteMuteRequest -> runner raises muteRevision (0 -> 1), mutes, and emits real confirming state!
        t += 20
        let senderEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: muteControl!, at: t)
        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 1)
        XCTAssertTrue(senderEff.contains(.mute(epS, true)))
        let confirmState = senderEff.sentControls(for: sID).first {
            if case .state(_, _, _, muted: true, muteRev: 1) = $0 { return true }
            return false
        }
        XCTAssertNotNil(confirmState)

        // Deliver Sender's REAL confirming state UNCHANGED to Mac -> updates to muted, muteRev=1, clears pending + alarm!
        t += 20
        let confirmEff = receiver.sendRaw(.link(epoch: epR, id: rID, .control(confirmState!)), at: t)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 1)
        XCTAssertNil(receiver.machine.pendingMuteRequest)
        XCTAssertNil(receiver.machine.lastMuteError)
        XCTAssertFalse(receiver.machine.state.alarms.contains { $0.kind == .muteConfirm })
        XCTAssertEqual(confirmEff.cancelledAlarms(kind: .muteConfirm).count, 1)

        // Now Mac requests Unmute -> id increments to 2, carries observed muteRev=1 -> iPad unmutes (rev 1 -> 2) -> confirms!
        t += 50
        let unmuteReqEff = receiver.sendRaw(.requestMute(false), at: t)
        let unmuteControl = unmuteReqEff.sentControls(for: rID).first {
            if case .muteRequest(_, id: 2, muted: false, muteRev: 1) = $0 { return true }
            return false
        }
        XCTAssertNotNil(unmuteControl)
        XCTAssertEqual(receiver.machine.state.active?.muted, true, "Still muted until iPad confirms unmute")

        t += 20
        let senderUnmuteEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: unmuteControl!, at: t)
        XCTAssertFalse(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 2)
        XCTAssertTrue(senderUnmuteEff.contains(.mute(epS, false)))
        let confirmUnmute = senderUnmuteEff.sentControls(for: sID).first {
            if case .state(_, _, _, muted: false, muteRev: 2) = $0 { return true }
            return false
        }!

        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(confirmUnmute)), at: t)
        XCTAssertEqual(receiver.machine.state.active?.muted, false)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 2)
        XCTAssertNil(receiver.machine.pendingMuteRequest)
        XCTAssertNil(receiver.machine.lastMuteError)
    }

    // MARK: - Mute Revision Refuses Delayed Unmute, No-Op Local Action Raises Rev, MUTE Always Accepted

    func testDelayedMacUnmuteRefusedAfterIPadMuteAndNoOpLocalActionAndMuteAlwaysAccepted() {
        var (sender, receiver, sID, rID, epS, epR, t) = makeConnectedPair()

        // Start from iPad muted (muteRev = 1), confirmed on Mac.
        t += 20
        let muteState1 = sender.sendRaw(.mute(true), at: t).sentControls(for: sID).first!
        XCTAssertEqual(sender.machine.state.muteRevision, 1)
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(muteState1)), at: t + 10)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 1)

        // 1. Delayed Mac Unmute race: Mac requests Unmute based on muteRev=1.
        t += 20
        let delayedUnmuteEff = receiver.sendRaw(.requestMute(false), at: t)
        let delayedUnmuteReq = delayedUnmuteEff.sentControls(for: rID).first!
        if case .muteRequest(_, id: 1, muted: false, muteRev: 1) = delayedUnmuteReq {
        } else {
            return XCTFail("Expected muteRequest(id: 1, muted: false, muteRev: 1)")
        }

        // Before delivery, iPad user unmutes (rev 2) and mutes again (rev 3)!
        t += 10
        _ = sender.sendRaw(.mute(false), at: t)
        XCTAssertEqual(sender.machine.state.muteRevision, 2)
        t += 10
        _ = sender.sendRaw(.mute(true), at: t)
        XCTAssertEqual(sender.machine.state.muteRevision, 3)
        XCTAssertTrue(sender.machine.state.muted)

        // Now Mac's delayed Unmute (fresh seq & id=1, obsolete muteRev=1) arrives at iPad -> MUST BE REFUSED!
        t += 10
        let refuseEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: delayedUnmuteReq, at: t)
        XCTAssertTrue(sender.machine.state.muted, "Delayed Mac unmute with obsolete muteRev MUST NOT open microphone")
        XCTAssertEqual(sender.machine.state.muteRevision, 3, "Refused request must not raise muteRevision")
        XCTAssertFalse(refuseEff.contains(.mute(epS, false)), "Refused unmute must never emit hardware unmute")
        let refusalState = refuseEff.sentControls(for: sID).first
        XCTAssertNotNil(refusalState, "Refused request must be answered immediately with current state")
        if case let .state(_, _, _, muted, rev) = refusalState {
            XCTAssertTrue(muted)
            XCTAssertEqual(rev, 3)
        } else {
            XCTFail("Expected current state answer on refusal")
        }

        // Deliver refusal state to Mac: Mac settles immediately to iPad's winning Muted(rev 3) without 3s timeout/unknown!
        t += 10
        let macSettleEff = receiver.sendRaw(.link(epoch: epR, id: rID, .control(refusalState!)), at: t)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 3)
        XCTAssertNil(receiver.machine.pendingMuteRequest, "iPad winning state must clear pending unmute immediately")
        XCTAssertNil(receiver.machine.lastMuteError)
        XCTAssertFalse(receiver.machine.isMuteStateUnknown(at: t))
        XCTAssertEqual(macSettleEff.cancelledAlarms(kind: .muteConfirm).count, 1)

        // 2. Local mute action that changes NOTHING (already muted -> local .mute(true)) MUST STILL raise muteRevision!
        t += 20
        let macUnmute2 = receiver.sendRaw(.requestMute(false), at: t).sentControls(for: rID).first! // baseRev=3
        let noOpLocalEff = sender.sendRaw(.mute(true), at: t + 5)
        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 4, "Local no-op mute action must raise muteRevision")
        XCTAssertFalse(noOpLocalEff.contains(.mute(epS, true)), "No-op local mute does not emit duplicate hardware effect")
        XCTAssertFalse(noOpLocalEff.sentControls(for: sID).isEmpty, "No-op local mute publishes fresh state with raised muteRev")

        // Mac's concurrent Unmute (muteRev=3) is now obsolete against rev 4 -> REFUSED! iPad wins!
        let refuse2Eff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: macUnmute2, at: t + 10)
        XCTAssertTrue(sender.machine.state.muted, "Concurrent no-op local mute must beat Mac unmute")
        XCTAssertEqual(sender.machine.state.muteRevision, 4)
        let refusalState2 = refuse2Eff.sentControls(for: sID).first!
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(refusalState2)), at: t + 15)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 4)
        XCTAssertNil(receiver.machine.pendingMuteRequest)

        // 3. MUTE exception: iPad unmutes locally (rev 4 -> 5, muted=false), then a delayed Mac MUTE request
        //    carrying an obsolete revision (muteRev=0!) arrives -> MUTE IS ALWAYS ACCEPTED!
        t += 20
        let unmutedState5 = sender.sendRaw(.mute(false), at: t).sentControls(for: sID).first!
        XCTAssertFalse(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 5)
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(unmutedState5)), at: t + 5)

        // Construct a delayed Mac MUTE request with an obsolete revision (muteRev=0 << 5).
        let staleSeq = (sender.machine.state.active?.seen ?? 0) + 1
        let obsoleteMuteReq = Control.muteRequest(seq: staleSeq, id: 10, muted: true, muteRev: 0)
        let acceptMuteEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: obsoleteMuteReq, at: t + 10)
        XCTAssertTrue(sender.machine.state.muted, "Request to MUTE must ALWAYS be accepted regardless of revision")
        XCTAssertEqual(sender.machine.state.muteRevision, 6, "Accepted MUTE request must raise muteRevision")
        XCTAssertTrue(acceptMuteEff.contains(.mute(epS, true)))
        let confirmedMute6 = acceptMuteEff.sentControls(for: sID).first!
        if case let .state(_, _, _, muted, rev) = confirmedMute6 {
            XCTAssertTrue(muted)
            XCTAssertEqual(rev, 6)
        } else {
            XCTFail("Expected state(muted: true, muteRev: 6)")
        }
    }

    // MARK: - 3-Second Timeout & Expired Control Trigger "Mute unknown", Fresh Verified Snapshot Clears It

    func testControlTimeoutAndUnconfirmedMuteTimeoutEnterMuteUnknownAndFreshSnapshotClears() {
        var (_, receiver, _, rID, _, epR, t) = makeConnectedPair()
        XCTAssertFalse(receiver.machine.isMuteStateUnknown(at: t))
        XCTAssertEqual(receiver.machine.muteDisplayState(at: t), .unmuted)

        // Part A: Last confirmed state becomes older than control timeout (3000 ms) while audio continues!
        // First confirm Muted on iPad.
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 2, ack: 2, capture: "running", muted: true, muteRev: 1))), at: t)
        XCTAssertEqual(receiver.machine.muteDisplayState(at: t), .muted)
        XCTAssertFalse(receiver.machine.isMuteStateUnknown(at: t))

        // Keep audio advancing past the 3000 ms sender deadline.
        let senderAlarm = receiver.machine.state.alarms.first { $0.kind == .sender && $0.link == rID }!
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(50)), at: t + 1_200)
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(100)), at: t + 2_400)
        XCTAssertEqual(receiver.machine.muteDisplayState(at: t + 2_400), .muted)

        // At senderAlarm.dueMs (3000 ms), control expires -> MUST become "Mute unknown" while routing continues!
        t = senderAlarm.dueMs
        _ = receiver.sendRaw(.fired(epoch: epR, senderAlarm), at: t)
        XCTAssertEqual(receiver.machine.state.active?.phase, .receiving, "Late-control routing preserved")
        XCTAssertEqual(receiver.machine.routedLinkID, rID, "Late-control route stays attached")
        XCTAssertTrue(receiver.machine.isControlDelayed)
        XCTAssertTrue(receiver.machine.isMuteStateUnknown(at: t), "Expired control must enter Mute unknown")
        XCTAssertEqual(receiver.machine.muteDisplayState(at: t), .unknown)

        // While Mute unknown (even though stale active.muted == true!), explicit MUTE request MUST still be sent!
        let reMuteEff = receiver.sendRaw(.requestMute(true), at: t + 20)
        let sentReMute = reMuteEff.sentControls(for: rID).first {
            if case .muteRequest(_, id: 1, muted: true, muteRev: 1) = $0 { return true }
            return false
        }
        XCTAssertNotNil(sentReMute, "Explicit MUTE must be sent while Mute unknown even when stale active.muted == true")

        // Fresh verified state snapshot clears Mute unknown and confirms new rev!
        t += 50
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 3, ack: 2, capture: "running", muted: true, muteRev: 2))), at: t)
        XCTAssertFalse(receiver.machine.isControlDelayed)
        XCTAssertFalse(receiver.machine.isMuteStateUnknown(at: t))
        XCTAssertEqual(receiver.machine.muteDisplayState(at: t), .muted)
        XCTAssertNil(receiver.machine.pendingMuteRequest)

        // Part B: Unconfirmed 3-second mute request timeout enters Mute unknown WITHOUT breaking the link!
        t += 20
        _ = receiver.sendRaw(.requestMute(false), at: t)
        let muteAlarm = receiver.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID }!
        XCTAssertEqual(muteAlarm.dueMs, t + Timing.receiverMuteConfirmTimeoutMs)

        // Keep link healthy with periodic still-muted snapshots at rev 2 and advancing audio packets.
        t += 1_000
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 4, ack: 2, capture: "running", muted: true, muteRev: 2))), at: t)
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(150)), at: t)
        XCTAssertNotNil(receiver.machine.pendingMuteRequest)

        t += 1_000
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 5, ack: 2, capture: "running", muted: true, muteRev: 2))), at: t)
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(200)), at: t)
        XCTAssertNotNil(receiver.machine.pendingMuteRequest)

        // Fire 3-second confirmation timeout!
        t = muteAlarm.dueMs
        let timeoutEff = receiver.sendRaw(.fired(epoch: epR, muteAlarm), at: t)
        XCTAssertNil(receiver.machine.pendingMuteRequest)
        XCTAssertEqual(receiver.machine.lastMuteError, .timedOut(desiredMuted: false))
        XCTAssertEqual(receiver.machine.lastMuteError?.displayText, "Device did not confirm unmute")
        XCTAssertTrue(receiver.machine.isMuteStateUnknown(at: t), "Timed-out mute request must enter Mute unknown")
        XCTAssertEqual(receiver.machine.muteDisplayState(at: t), .unknown)
        XCTAssertEqual(receiver.machine.state.active?.id, rID, "Timeout must NOT close or disrupt the link")
        XCTAssertEqual(receiver.machine.state.active?.phase, .receiving)
        XCTAssertTrue(timeoutEff.contains(.notify("Device did not confirm unmute")))

        // A subsequent fresh verified state snapshot clears Mute unknown!
        t += 100
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 6, ack: 2, capture: "running", muted: true, muteRev: 2))), at: t)
        XCTAssertFalse(receiver.machine.isMuteStateUnknown(at: t), "Fresh verified snapshot must clear Mute unknown")
        XCTAssertEqual(receiver.machine.muteDisplayState(at: t), .muted)
    }

    // MARK: - 4. Old Links, Repeats, Out-of-Order IDs, and Pre-ChannelOpen Controls

    func testSenderIgnoresOldLinksRepeatsOutOfOrderAndPreChannelOpenMuteRequests() {
        var (sender, _, sID, _, epS, _, t) = makeConnectedPair()

        // 1. Fresh request id=5 -> emits .remoteMuteRequest -> mutes iPad (rev 0 -> 1).
        t += 20
        let seq1 = (sender.machine.state.active?.seen ?? 0) + 1
        let eff1 = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: .muteRequest(seq: seq1, id: 5, muted: true, muteRev: 0), at: t)
        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 1)
        XCTAssertTrue(eff1.contains(.mute(epS, true)))

        // iPad user taps Unmute locally (rev 1 -> 2).
        t += 20
        _ = sender.sendRaw(.mute(false), at: t)
        XCTAssertFalse(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 2)

        // 2. Repeat id=5 (with fresh ctl seq) -> MUST do nothing!
        t += 20
        let seq2 = (sender.machine.state.active?.seen ?? 0) + 1
        let effRepeat = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: .muteRequest(seq: seq2, id: 5, muted: true, muteRev: 2), at: t)
        XCTAssertFalse(sender.machine.state.muted, "Repeated request ID must not re-apply mute")
        XCTAssertTrue(effRepeat.isEmpty)

        // 3. Out-of-order id=4 < 5 (with fresh ctl seq) -> MUST do nothing!
        t += 20
        let seq3 = (sender.machine.state.active?.seen ?? 0) + 1
        let effOOO = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: .muteRequest(seq: seq3, id: 4, muted: true, muteRev: 2), at: t)
        XCTAssertFalse(sender.machine.state.muted, "Out-of-order request ID must do nothing")
        XCTAssertTrue(effOOO.isEmpty)

        // 4. Stale ctl seq (<= seen) with higher id=6 -> dropped by wire-protocol stale seq check!
        t += 20
        let effStaleSeq = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: .muteRequest(seq: seq3, id: 6, muted: true, muteRev: 2), at: t)
        XCTAssertFalse(sender.machine.state.muted)
        XCTAssertTrue(effStaleSeq.isEmpty)

        // 5. Old / unknown link ID or wrong epoch -> MUST do nothing!
        t += 20
        let oldLinkID = UUID()
        XCTAssertTrue(deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: oldLinkID, control: .muteRequest(seq: 1, id: 99, muted: true, muteRev: 2), at: t).isEmpty)
        XCTAssertTrue(deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS &- 1, linkID: sID, control: .muteRequest(seq: seq3 + 1, id: 99, muted: true, muteRev: 2), at: t).isEmpty)
        XCTAssertFalse(sender.machine.state.muted)

        // 6. .2: Premature pre-.channelOpen muteRequest(seq: 1, id: 1) MUST NOT advance `seen`
        //    OR consume `id: 1`; after promotion to active, `seq: 1` (health) and `id: 1` (muteRequest) BOTH succeed!
        var freshSender = MachineDriver(SenderMachine())
        var t2: UInt64 = 5_000
        _ = freshSender.sendRaw(.credential(active: TestFixtures.revision1), at: t2)
        _ = freshSender.sendRaw(.foreground(true), at: t2)
        _ = freshSender.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: t2)
        let ep2 = freshSender.machine.state.epoch
        t2 += 10
        _ = freshSender.sendRaw(.permission(ep2, granted: true), at: t2)
        _ = freshSender.sendRaw(.capture(ep2, .running), at: t2)
        let stagedID = freshSender.machine.state.staged!.id
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .opened(.success(TestFixtures.boundary))), at: t2)
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .created(.success(()))), at: t2)
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .prepared(.success(TestFixtures.offerSDP))), at: t2)
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .negotiated(.success(TestFixtures.answerSDP))), at: t2)

        // Send premature muteRequest(seq: 1, id: 1) BEFORE .channelOpen during .applying -> dropped!
        let prematureEff = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .control(.muteRequest(seq: 1, id: 1, muted: true, muteRev: 0))), at: t2)
        XCTAssertTrue(prematureEff.isEmpty)
        XCTAssertEqual(freshSender.machine.state.staged?.seen, 0, "Premature pre-channel control must not advance seen")
        XCTAssertFalse(freshSender.machine.state.muted)

        // Complete apply, verify, open channel, and promote link to ACTIVE using seq: 1 health!
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .channelOpen), at: t2 + 5)
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .applied(.success(()))), at: t2 + 10)
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: t2 + 15)
        XCTAssertEqual(freshSender.machine.state.staged?.seen, 0, "Premature request must not have been buffered or replayed")
        XCTAssertFalse(freshSender.machine.state.muted)

        // Promote staged link to active with health(seq: 1) — proves `seen` was truly still 0!
        _ = freshSender.sendRaw(.link(epoch: ep2, id: stagedID, .control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true))), at: t2 + 25)
        XCTAssertEqual(freshSender.machine.state.active?.id, stagedID, "Link promoted to active with seq=1")
        XCTAssertEqual(freshSender.machine.state.active?.seen, 1)

        // Now exercise the EXACT SAME request ID `id: 1` on the promoted active link -> MUST SUCCEED!
        let postPromoEff = deliverRemoteMuteViaRunnerOwner(on: &freshSender, epoch: ep2, linkID: stagedID, control: .muteRequest(seq: 2, id: 1, muted: true, muteRev: 0), at: t2 + 30)
        XCTAssertTrue(freshSender.machine.state.muted, "Premature pre-channel request must not have consumed id=1")
        XCTAssertTrue(postPromoEff.contains(.mute(ep2, true)))
        XCTAssertEqual(freshSender.machine.state.muteRevision, 1)
    }

    // MARK: - 5. Races: Tap on iPad Against Tap on Mac

    func testRace_SimultaneousMuteTapOnIPadAndMacConvergesWithoutError() {
        var (sender, receiver, sID, rID, epS, epR, t) = makeConnectedPair()

        // t: iPad user taps Mute (rev 0 -> 1) AND Mac user taps Mute (baseRev 0) before either message crosses the wire!
        t += 20
        let iPadEff = sender.sendRaw(.mute(true), at: t)
        let iPadState = iPadEff.sentControls(for: sID).first!

        let macEff = receiver.sendRaw(.requestMute(true), at: t)
        let macReq = macEff.sentControls(for: rID).first!
        XCTAssertEqual(receiver.machine.pendingMuteRequest?.desiredMuted, true)

        // Messages cross in flight and arrive on opposite ends.
        t += 25
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(iPadState)), at: t)
        // Mac immediately confirms because iPad's state matches desiredMuted == true with rev 1 > baseRev 0!
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 1)
        XCTAssertNil(receiver.machine.pendingMuteRequest)
        XCTAssertNil(receiver.machine.lastMuteError)

        // Mac's MUTE request arrives at iPad, which is already muted: MUTE exception accepts it,
        // raises muteRevision (1 -> 2), emits no duplicate hardware mute, and publishes state(muted: true, muteRev: 2).
        let sReplyEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: macReq, at: t)
        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 2)
        XCTAssertFalse(sReplyEff.contains(.mute(epS, true)), "Already muted; no duplicate hardware mute call")
        let sReplyState = sReplyEff.sentControls(for: sID).first!
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(sReplyState)), at: t + 20)

        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 2)
        XCTAssertNil(receiver.machine.pendingMuteRequest)
        XCTAssertNil(receiver.machine.lastMuteError)
    }

    func testRace_MacMutesThenIPadImmediatelyUnmutes_IPadWinsAndBothConverge() {
        var (sender, receiver, sID, rID, epS, epR, t) = makeConnectedPair()

        // Mac taps Mute -> sends muteRequest(id: 1, muted: true, muteRev: 0).
        t += 20
        let macEff = receiver.sendRaw(.requestMute(true), at: t)
        let macReq = macEff.sentControls(for: rID).first!

        // iPad receives Mac's Mute (applies true, rev 1), then iPad user immediately taps Unmute (rev 2).
        t += 20
        let sEff1 = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: macReq, at: t)
        let stateTrue = sEff1.sentControls(for: sID).first!
        XCTAssertTrue(sender.machine.state.muted)

        t += 5
        let sEff2 = sender.sendRaw(.mute(false), at: t)
        let stateFalse = sEff2.sentControls(for: sID).first!
        XCTAssertFalse(sender.machine.state.muted)

        // Ordered SCTP `ctl` delivers stateTrue (rev 1) then stateFalse (rev 2) to Mac.
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(stateTrue)), at: t)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertNil(receiver.machine.pendingMuteRequest)

        t += 5
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(stateFalse)), at: t)
        XCTAssertEqual(receiver.machine.state.active?.muted, false, "iPad owns mute and wins the race")
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 2)
        XCTAssertNil(receiver.machine.pendingMuteRequest)
        XCTAssertNil(receiver.machine.lastMuteError)
    }

    func testRace_IPadTogglesMuteThenUnmuteBeforeMacMuteArrives_MuteExceptionAcceptsAndConverges() {
        var (sender, receiver, sID, rID, epS, epR, t) = makeConnectedPair()

        // iPad taps Mute (rev 1, muted=true) then Unmute (rev 2, muted=false).
        t += 20
        let s1 = sender.sendRaw(.mute(true), at: t).sentControls(for: sID).first!
        t += 5
        let s2 = sender.sendRaw(.mute(false), at: t).sentControls(for: sID).first!

        // Meanwhile Mac (still seeing unmuted at rev 0) tapped Mute (id: 1, muted: true, muteRev: 0).
        let macReq = receiver.sendRaw(.requestMute(true), at: t).sentControls(for: rID).first!

        // Mac receives iPad's s1 (true, rev 1) then s2 (false, rev 2).
        t += 15
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(s1)), at: t)
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(s2)), at: t + 5)
        XCTAssertEqual(receiver.machine.state.active?.muted, false)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 2)

        // Now Mac's MUTE request (muteRev: 0 < 2) arrives at iPad -> MUTE exception ALWAYS accepts (rev 3, muted=true)!
        t += 15
        let s3 = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: macReq, at: t).sentControls(for: sID).first!
        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 3)

        // Mac receives s3 -> both converge cleanly on muted == true!
        t += 15
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(s3)), at: t)
        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 3)
        XCTAssertNil(receiver.machine.pendingMuteRequest)
    }

    // MARK: - 6. Receiver Disabled States, Stall, and Explicit Sleep/Wake + Obsolete Alarm

    func testReceiverDisablesMuteWhenNoLinkOrStalledAndClearsPendingOnStall() {
        var receiver = MachineDriver(ReceiverMachine())
        XCTAssertFalse(receiver.machine.canRequestMute)
        XCTAssertTrue(receiver.sendRaw(.requestMute(true), at: 1_000).isEmpty)

        var (_, activeRx, _, rID, _, epR, t) = makeConnectedPair()
        t += 20
        _ = activeRx.sendRaw(.requestMute(true), at: t)
        XCTAssertNotNil(activeRx.machine.pendingMuteRequest)

        // Audio stalls -> cancels .muteConfirm, clears pendingMuteRequest, disables canRequestMute!
        let audioAlarm = activeRx.machine.state.alarms.first { $0.kind == .audio && $0.link == rID }!
        let stallEff = activeRx.sendRaw(.fired(epoch: epR, audioAlarm), at: audioAlarm.dueMs)
        XCTAssertEqual(activeRx.machine.state.active?.phase, .stalled)
        XCTAssertFalse(activeRx.machine.canRequestMute)
        XCTAssertNil(activeRx.machine.pendingMuteRequest)
        XCTAssertEqual(stallEff.cancelledAlarms(kind: .muteConfirm).count, 1)
        XCTAssertTrue(activeRx.sendRaw(.requestMute(true), at: audioAlarm.dueMs + 10).isEmpty)
    }

    func testPendingMuteRequestSleepWakeClearsPendingAndIgnoresObsoleteAlarm() {
        var (_, rx, _, rID, _, epBeforeSleep, t) = makeConnectedPair()

        // Arm a pending mute request and capture the exact .muteConfirm alarm.
        t += 20
        _ = rx.sendRaw(.requestMute(true), at: t)
        XCTAssertNotNil(rx.machine.pendingMuteRequest)
        let obsoleteMuteAlarm = rx.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID }!

        // Send actual .sleep event!
        t += 100
        let sleepEff = rx.sendRaw(.sleep, at: t)
        XCTAssertTrue(rx.machine.state.asleep)
        XCTAssertNil(rx.machine.pendingMuteRequest, "Sleep must clear pendingMuteRequest")
        XCTAssertNil(rx.machine.lastMuteError)
        XCTAssertFalse(rx.machine.canRequestMute)
        XCTAssertFalse(rx.machine.state.alarms.contains(obsoleteMuteAlarm))
        XCTAssertEqual(sleepEff.cancelledAlarms(kind: .muteConfirm).count, 1)
        XCTAssertTrue(rx.sendRaw(.requestMute(true), at: t + 10).isEmpty, "Requests while asleep must do nothing")

        // Wake Mac back up.
        t += 500
        _ = rx.sendRaw(.wake, at: t)
        XCTAssertFalse(rx.machine.state.asleep)
        XCTAssertNil(rx.machine.pendingMuteRequest)
        XCTAssertNil(rx.machine.lastMuteError)
        XCTAssertFalse(rx.machine.isMuteStateUnknown(at: t))

        // Fire the obsolete .muteConfirm alarm under BOTH the old pre-sleep epoch and the new post-wake epoch!
        let fireTime = max(t + 10, obsoleteMuteAlarm.dueMs)
        let staleEpochEff = rx.sendRaw(.fired(epoch: epBeforeSleep, obsoleteMuteAlarm), at: fireTime)
        let newEpochEff = rx.sendRaw(.fired(epoch: rx.machine.state.epoch, obsoleteMuteAlarm), at: fireTime + 10)
        XCTAssertTrue(staleEpochEff.isEmpty, "Obsolete pre-sleep muteConfirm alarm must emit zero effects")
        XCTAssertTrue(newEpochEff.isEmpty, "Obsolete muteConfirm alarm on new epoch must emit zero effects")
        XCTAssertNil(rx.machine.lastMuteError, "Obsolete muteConfirm alarm must not surface timeout error")
        XCTAssertFalse(rx.machine.isMuteStateUnknown(at: fireTime + 10))
    }

    // MARK: - Explicit Mute When Already Muted & Verified State Seq vs Ping

    func testExplicitMuteAlwaysSentEvenWhenStoredMutedWhileUnmuteDeduplicates() {
        var (_, rx, _, rID, _, epR, t) = makeConnectedPair()

        // Confirm unmuted (default): same-value unmute optimization still skips redundant Unmute.
        XCTAssertEqual(rx.machine.state.active?.muted, false)
        XCTAssertTrue(rx.sendRaw(.requestMute(false), at: t + 10).isEmpty, "Redundant unmute when already confirmed unmuted is a no-op")

        // Confirm Muted at rev 1 (and NOT machine-unknown).
        t += 20
        _ = rx.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 2, ack: 2, capture: "running", muted: true, muteRev: 1))), at: t)
        XCTAssertEqual(rx.machine.state.active?.muted, true)
        XCTAssertFalse(rx.machine.isMuteStateUnknown(at: t))

        // Explicit MUTE (`true`) MUST STILL emit `.muteRequest(muted: true)` even when
        // stored `active.muted == true` and `!isMuteStateUnknown(at:)` (e.g. during runner audio contradiction)!
        t += 20
        let muteEff = rx.sendRaw(.requestMute(true), at: t)
        let sentMute = muteEff.sentControls(for: rID).first {
            if case .muteRequest(_, id: 1, muted: true, muteRev: 1) = $0 { return true }
            return false
        }
        XCTAssertNotNil(sentMute, "Explicit MUTE must be sent even when stored active.muted == true")
        XCTAssertEqual(rx.machine.pendingMuteRequest?.desiredMuted, true)

        // Duplicate pending MUTE suppression is retained while request 1 is pending.
        let dupEff = rx.sendRaw(.requestMute(true), at: t + 10)
        XCTAssertTrue(dupEff.isEmpty, "Duplicate pending MUTE request must still be suppressed")
    }

    func testPingDoesNotAdvanceActiveLastVerifiedStateSeq() {
        var (_, rx, _, rID, _, epR, t) = makeConnectedPair()
        XCTAssertEqual(rx.machine.activeLastVerifiedStateSeq, 1)

        // Verified state seq=2 advances activeLastVerifiedStateSeq to 2.
        t += 20
        _ = rx.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 2, ack: 2, capture: "running", muted: true, muteRev: 1))), at: t)
        XCTAssertEqual(rx.machine.state.active?.seen, 2)
        XCTAssertEqual(rx.machine.activeLastVerifiedStateSeq, 2)

        // Unrelated ping seq=3 advances active.seen to 3, emits pong, but MUST NOT advance activeLastVerifiedStateSeq!
        t += 20
        let pingEff = rx.sendRaw(.link(epoch: epR, id: rID, .control(.ping(seq: 3, ns: 99_999))), at: t)
        XCTAssertTrue(pingEff.sentControls(for: rID).contains {
            if case .pong(_, ns: 99_999) = $0 { return true }
            return false
        })
        XCTAssertEqual(rx.machine.state.active?.seen, 3)
        XCTAssertEqual(rx.machine.activeLastVerifiedStateSeq, 2, "Ping must NOT advance activeLastVerifiedStateSeq")

        // Subsequent verified state seq=4 advances activeLastVerifiedStateSeq to 4.
        t += 20
        _ = rx.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: 4, ack: 2, capture: "running", muted: true, muteRev: 1))), at: t)
        XCTAssertEqual(rx.machine.activeLastVerifiedStateSeq, 4)
    }

    // MARK: - 8. Retry Outstanding Mute After Fresh Selected Health Across Interruption Race

    private func makeStagedVerifiedPair(
        startMs: UInt64 = 1_000
    ) -> (
        sender: MachineDriver<SenderMachine>,
        receiver: MachineDriver<ReceiverMachine>,
        senderLinkID: UUID,
        receiverLinkID: UUID,
        epochS: UInt64,
        epochR: UInt64,
        initState: Control,
        initHealth: Control,
        nowMs: UInt64
    ) {
        var sender = MachineDriver(SenderMachine())
        var receiver = MachineDriver(ReceiverMachine())
        var t = startMs

        _ = sender.sendRaw(.credential(active: TestFixtures.revision1), at: t)
        _ = sender.sendRaw(.foreground(true), at: t)
        _ = receiver.sendRaw(.credential(active: TestFixtures.revision1), at: t)
        _ = receiver.sendRaw(.boot(Timing.defaultPort), at: t)
        t += 10
        _ = receiver.sendRaw(
            .listener(
                token: receiver.machine.state.listenerToken,
                .listening(
                    address: TestFixtures.receiverBoundary.localAddress,
                    index: TestFixtures.receiverBoundary.localInterfaceIndex,
                    port: Timing.defaultPort
                ),
                invalidLinks: []
            ),
            at: t
        )

        _ = sender.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: t)
        let epochS = sender.machine.state.epoch
        t += 10
        _ = sender.sendRaw(.permission(epochS, granted: true), at: t)
        t += 10
        _ = sender.sendRaw(.capture(epochS, .running), at: t)
        let senderLinkID = sender.machine.state.staged!.id
        let sessionID = sender.machine.state.staged!.session

        t += 10
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .opened(.success(TestFixtures.boundary))), at: t)
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .created(.success(()))), at: t)
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .prepared(.success(TestFixtures.offerSDP))), at: t)

        let receiverLinkID = UUID()
        let ticket = UUID()
        let epochR = receiver.machine.state.epoch
        _ = receiver.sendRaw(
            .offer(
                id: receiverLinkID,
                ticket: ticket,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: sessionID,
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: t
        )
        t += 10
        _ = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .created(.success(()))), at: t)
        _ = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))), at: t)
        _ = receiver.sendRaw(.output(token: receiver.machine.state.outputToken, .running), at: t)
        _ = receiver.sendRaw(.replied(id: receiverLinkID, ticket: ticket, .success(())), at: t)

        t += 10
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .negotiated(.success(TestFixtures.answerSDP))), at: t)
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .applied(.success(()))), at: t)
        t += 10
        _ = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: t)
        let sOpenEff = sender.sendRaw(.link(epoch: epochS, id: senderLinkID, .channelOpen), at: t)
        let initState = sOpenEff.sentControls(for: senderLinkID).first!

        _ = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)), at: t)
        let rOpenEff = receiver.sendRaw(.link(epoch: epochR, id: receiverLinkID, .channelOpen), at: t)
        let initHealth = rOpenEff.sentControls(for: receiverLinkID).first!

        return (sender, receiver, senderLinkID, receiverLinkID, epochS, epochR, initState, initHealth, t)
    }

    func testMustFix2_OutstandingMuteRetriesAfterFreshSelectedHealthAcrossInterruptionBetweenSelectionAndPromotion() {
        // --- Part 1: Exact interruption between Mac selection and iPad promotion (stays interrupted -> periodic health retry) ---
        var (sender, receiver, sID, rID, epS, epR, initState, initHealth, t) = makeStagedVerifiedPair()

        // Mac receives initial running snapshot + RTP packets -> promotes link and emits selected health (in flight!).
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(initState)), at: t)
        let rSelEff = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(5)), at: t)
        let firstSelectedHealth = rSelEff.sentControls(for: rID).last!
        XCTAssertEqual(receiver.machine.state.active?.id, rID)
        XCTAssertTrue(receiver.machine.canRequestMute)
        XCTAssertNil(sender.machine.state.active, "Sender has not yet promoted link")

        // Before firstSelectedHealth arrives, iPad capture enters interruption -> advances proofFloor to 2!
        t += 5
        let intEff = sender.sendRaw(.capture(epS, .interrupted), at: t)
        let interruptedState = intEff.sentControls(for: sID).first!
        XCTAssertEqual(sender.machine.state.staged?.proofFloor, 2)

        // Mac clicks Mute while link is selected on Mac (still staged on iPad)!
        t += 5
        let muteReqEff = receiver.sendRaw(.requestMute(true), at: t)
        let initialMuteReq = muteReqEff.sentControls(for: rID).first!
        guard case let .muteRequest(initialSeq, id: initialReqID, muted: true, muteRev: 0) = initialMuteReq else {
            return XCTFail("Expected initial muteRequest(id: 1, muted: true, muteRev: 0), got \(initialMuteReq)")
        }
        XCTAssertEqual(initialReqID, 1)
        let originalMuteConfirmAlarm = receiver.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID }!
        let originalDeadline = originalMuteConfirmAlarm.dueMs
        XCTAssertEqual(originalDeadline, t + Timing.receiverMuteConfirmTimeoutMs)

        // Ordered channel delivers initHealth, firstSelectedHealth (obsolete ack 1 < proofFloor 2), and initialMuteReq to iPad.
        t += 15
        _ = sender.sendRaw(.link(epoch: epS, id: sID, .control(initHealth)), at: t)
        _ = sender.sendRaw(.link(epoch: epS, id: sID, .control(firstSelectedHealth)), at: t)
        XCTAssertNil(sender.machine.state.active, "Obsolete health ack < proofFloor must NOT promote staged link")
        XCTAssertEqual(sender.machine.state.staged?.id, sID)

        let droppedEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: initialMuteReq, at: t)
        XCTAssertTrue(droppedEff.isEmpty, "Mute arriving while link is still staged is discarded by SenderMachine")
        XCTAssertFalse(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 0)

        // Mac receives iPad's interrupted state (advancing lastEchoableSeq to 2), keeping pendingMuteRequest & original deadline.
        t += 15
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(interruptedState)), at: t)
        XCTAssertEqual(receiver.machine.state.active?.phase, .paused)
        XCTAssertEqual(receiver.machine.pendingMuteRequest?.requestID, 1)
        XCTAssertEqual(receiver.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID }?.dueMs, originalDeadline)

        // Mac's periodic .health fires -> emits fresh selected health(ack: 2) IMMEDIATELY followed by retried Mute!
        let healthAlarm = receiver.machine.state.alarms.first { $0.kind == .health && $0.link == rID }!
        t = max(t, healthAlarm.dueMs)
        XCTAssertLessThan(t, originalDeadline)
        let retryEff = receiver.sendRaw(.fired(epoch: epR, healthAlarm), at: t)
        let sentControls = retryEff.sentControls(for: rID)
        XCTAssertEqual(sentControls.count, 2, "Fresh selected health must be immediately followed by retried Mute")

        guard case let .health(hSeq, ack: hAck, rx: _, selected: true, output: true) = sentControls[0] else {
            return XCTFail("Expected fresh selected health first, got \(sentControls)")
        }
        XCTAssertEqual(hAck, 2)

        guard case let .muteRequest(retrySeq, id: retryReqID, muted: true, muteRev: 0) = sentControls[1] else {
            return XCTFail("Expected retried muteRequest second, got \(sentControls)")
        }
        XCTAssertEqual(retryReqID, initialReqID, "Retry MUST reuse original request ID")
        XCTAssertGreaterThan(retrySeq, initialSeq, "Retry MUST use fresh control sequence")
        XCTAssertEqual(retrySeq, hSeq &+ 1, "Retried muteRequest must immediately follow selected health")

        // Original .muteConfirm deadline MUST NOT be re-armed or postponed!
        XCTAssertFalse(retryEff.contains { if case .arm(_, let a) = $0, a.kind == .muteConfirm { return true }; return false })
        XCTAssertEqual(
            receiver.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID }?.dueMs,
            originalDeadline,
            "Original confirmation deadline must remain untouched"
        )

        // Deliver fresh selected health then retried Mute to iPad -> iPad promotes link AND applies Mute!
        t += 15
        _ = sender.sendRaw(.link(epoch: epS, id: sID, .control(sentControls[0])), at: t)
        XCTAssertEqual(sender.machine.state.active?.id, sID, "Fresh selected health with ack=2 must promote link")
        let acceptedEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: sentControls[1], at: t)
        XCTAssertTrue(sender.machine.state.muted, "Retried Mute after promotion MUST mute iPad")
        XCTAssertEqual(sender.machine.state.muteRevision, 1)
        XCTAssertTrue(acceptedEff.contains(.mute(epS, true)))

        let confirmState = acceptedEff.sentControls(for: sID).first!
        t += 15
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(confirmState)), at: t)
        XCTAssertEqual(receiver.machine.state.active?.muted, true)
        XCTAssertEqual(receiver.machine.state.active?.muteRevision, 1)
        XCTAssertNil(receiver.machine.pendingMuteRequest)

        // When interruption ends and capture resumes, capture resumes MUTED!
        t += 20
        _ = sender.sendRaw(.capture(epS, .running), at: t)
        XCTAssertTrue(sender.machine.state.muted, "Capture must resume muted after interrupted-establishment Mute")

        // --- Part 1b: Interruption + rapid recovery to running before periodic health (immediate re-selection retry!) ---
        do {
            var (sB, rB, sIDB, rIDB, epSB, epRB, initStateB, initHealthB, tB) = makeStagedVerifiedPair(startMs: 25_000)
            tB += 20
            _ = rB.sendRaw(.link(epoch: epRB, id: rIDB, .control(initStateB)), at: tB)
            let selEffB = rB.sendRaw(.link(epoch: epRB, id: rIDB, .packets(5)), at: tB)
            let firstHealthB = selEffB.sentControls(for: rIDB).last!

            // iPad enters interruption (proofFloor=2), Mac clicks Mute, obsolete health & Mute discarded on staged link.
            tB += 5
            let intStateB = sB.sendRaw(.capture(epSB, .interrupted), at: tB).sentControls(for: sIDB).first!
            tB += 5
            let mute1B = rB.sendRaw(.requestMute(true), at: tB).sentControls(for: rIDB).first!
            let deadlineB = rB.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rIDB }!.dueMs
            tB += 10
            _ = sB.sendRaw(.link(epoch: epSB, id: sIDB, .control(initHealthB)), at: tB)
            _ = sB.sendRaw(.link(epoch: epSB, id: sIDB, .control(firstHealthB)), at: tB)
            XCTAssertTrue(deliverRemoteMuteViaRunnerOwner(on: &sB, epoch: epSB, linkID: sIDB, control: mute1B, at: tB).isEmpty)
            XCTAssertNil(sB.machine.state.active)
            XCTAssertFalse(sB.machine.state.muted)

            // Mac sees interrupted state, then iPad rapidly recovers to .running (proofFloor=3) BEFORE periodic health!
            tB += 10
            _ = rB.sendRaw(.link(epoch: epRB, id: rIDB, .control(intStateB)), at: tB)
            tB += 20
            let runningStateB = sB.sendRaw(.capture(epSB, .running), at: tB).sentControls(for: sIDB).first!
            tB += 10
            let unselEffB = rB.sendRaw(.link(epoch: epRB, id: rIDB, .control(runningStateB)), at: tB)
            // Unselected health on .paused -> .verifying must NOT emit a Mute retry!
            let unselControlsB = unselEffB.sentControls(for: rIDB)
            XCTAssertEqual(unselControlsB.count, 1)
            if case .health(_, _, _, selected: false, _) = unselControlsB[0] {
            } else {
                XCTFail("Expected unselected health on verifying transition, got \(unselControlsB)")
            }
            _ = sB.sendRaw(.link(epoch: epSB, id: sIDB, .control(unselControlsB[0])), at: tB + 5)

            // Fresh RTP packets on Mac re-select active link immediately -> emits fresh selected health + retried Mute!
            tB += 20
            let reSelEffB = rB.sendRaw(.link(epoch: epRB, id: rIDB, .packets(10)), at: tB)
            let reSelControlsB = reSelEffB.sentControls(for: rIDB)
            XCTAssertEqual(reSelControlsB.count, 2)
            XCTAssertEqual(rB.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rIDB }?.dueMs, deadlineB)
            _ = sB.sendRaw(.link(epoch: epSB, id: sIDB, .control(reSelControlsB[0])), at: tB + 10)
            XCTAssertEqual(sB.machine.state.active?.id, sIDB)
            let accB = deliverRemoteMuteViaRunnerOwner(on: &sB, epoch: epSB, linkID: sIDB, control: reSelControlsB[1], at: tB + 10)
            XCTAssertTrue(sB.machine.state.muted, "Retried Mute after re-selection on running recovery MUST mute iPad")
            XCTAssertEqual(sB.machine.state.muteRevision, 1)
            _ = rB.sendRaw(.link(epoch: epRB, id: rIDB, .control(accB.sentControls(for: sIDB).first!)), at: tB + 20)
            XCTAssertNil(rB.machine.pendingMuteRequest)
            XCTAssertEqual(rB.machine.state.active?.muted, true)
        }

        // --- Part 2: Sender deduplication when initial Mute already landed before retry arrives ---
        t += 20
        let rHealthAfterResume = receiver.sendRaw(.link(epoch: epR, id: rID, .control(sender.sendRaw(.mute(false), at: t).sentControls(for: sID).first!)), at: t + 10)
        _ = rHealthAfterResume
        // Bring link back to receiving on Mac so Mac can request Mute #2.
        t += 30
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(20)), at: t)
        let mute2Eff = receiver.sendRaw(.requestMute(true), at: t + 5)
        let mute2First = mute2Eff.sentControls(for: rID).first!
        // Fire periodic health BEFORE confirmation arrives -> produces retry with SAME id=2!
        let hAlarm2 = receiver.machine.state.alarms.first { $0.kind == .health && $0.link == rID }!
        t = max(t + 10, hAlarm2.dueMs)
        let retry2Controls = receiver.sendRaw(.fired(epoch: epR, hAlarm2), at: t).sentControls(for: rID)
        XCTAssertEqual(retry2Controls.count, 2)
        // Deliver initial mute2First (succeeds: rev 2 -> 3), then deliver health + retry2 (same id=2 -> deduplicated!).
        let applyFirst = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: mute2First, at: t + 10)
        XCTAssertTrue(sender.machine.state.muted)
        XCTAssertEqual(sender.machine.state.muteRevision, 3)
        XCTAssertTrue(applyFirst.contains(.mute(epS, true)))
        _ = sender.sendRaw(.link(epoch: epS, id: sID, .control(retry2Controls[0])), at: t + 15)
        let dupRetryEff = deliverRemoteMuteViaRunnerOwner(on: &sender, epoch: epS, linkID: sID, control: retry2Controls[1], at: t + 15)
        XCTAssertTrue(dupRetryEff.isEmpty, "Sender deduplication must ignore retried Mute when original already applied")
        XCTAssertEqual(sender.machine.state.muteRevision, 3)

        // Confirm mute #2 on Mac so we can test Unmute non-retry!
        let confirm2 = applyFirst.sentControls(for: sID).first!
        t += 25
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(confirm2)), at: t)
        XCTAssertNil(receiver.machine.pendingMuteRequest)

        // --- Part 3: NEVER retry for Unmute! ---
        t += 20
        let unmuteEff = receiver.sendRaw(.requestMute(false), at: t)
        XCTAssertEqual(receiver.machine.pendingMuteRequest?.desiredMuted, false)
        XCTAssertEqual(unmuteEff.sentControls(for: rID).count, 1)
        let hAlarmUnmute = receiver.machine.state.alarms.first { $0.kind == .health && $0.link == rID }!
        t = max(t + 10, hAlarmUnmute.dueMs)
        let unmuteHealthControls = receiver.sendRaw(.fired(epoch: epR, hAlarmUnmute), at: t).sentControls(for: rID)
        XCTAssertEqual(unmuteHealthControls.count, 1, "Unmute must NEVER be retried after fresh selected health")
        if case .health(_, _, _, selected: true, _) = unmuteHealthControls[0] {
        } else {
            XCTFail("Expected only selected health, got \(unmuteHealthControls)")
        }
        // Cancel pending Unmute by firing its timeout (or confirming).
        let unmuteTimeout = receiver.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID }!
        t = max(t + 10, unmuteTimeout.dueMs)
        _ = receiver.sendRaw(.fired(epoch: epR, unmuteTimeout), at: t)
        XCTAssertNil(receiver.machine.pendingMuteRequest)

        // --- Part 4: Original deadline expires cleanly & stops retrying, AND never retries across link replacement! ---
        var (_, rx2, _, rID2, _, epR2, t2) = makeConnectedPair(startMs: 50_000)
        t2 += 20
        let reqAt = t2
        _ = rx2.sendRaw(.requestMute(true), at: reqAt)
        let deadAlarm = rx2.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID2 }!
        XCTAssertEqual(deadAlarm.dueMs, reqAt + Timing.receiverMuteConfirmTimeoutMs)

        // Fire two periodic health ticks while keeping packets/sender alive -> retries occur, deadline NEVER moves!
        for stepIdx in 1...2 {
            let ha = rx2.machine.state.alarms.first { $0.kind == .health && $0.link == rID2 }!
            t2 = max(t2 + 10, ha.dueMs)
            _ = rx2.sendRaw(.link(epoch: epR2, id: rID2, .packets(UInt64(10 * stepIdx))), at: t2)
            let ctrls = rx2.sendRaw(.fired(epoch: epR2, ha), at: t2).sentControls(for: rID2)
            XCTAssertEqual(ctrls.count, 2, "Pending Mute must retry after selected health #\(stepIdx)")
            XCTAssertEqual(
                rx2.machine.state.alarms.first { $0.kind == .muteConfirm && $0.link == rID2 }?.dueMs,
                deadAlarm.dueMs,
                "Original deadline must never be postponed by retries"
            )
        }

        // Fire original deadline -> times out, and subsequent health emits ZERO muteRequest retries!
        t2 = max(t2 + 10, deadAlarm.dueMs)
        _ = rx2.sendRaw(.link(epoch: epR2, id: rID2, .packets(50)), at: t2)
        _ = rx2.sendRaw(.fired(epoch: epR2, deadAlarm), at: t2)
        XCTAssertNil(rx2.machine.pendingMuteRequest)
        XCTAssertEqual(rx2.machine.lastMuteError, .timedOut(desiredMuted: true))
        let haAfterTimeout = rx2.machine.state.alarms.first { $0.kind == .health && $0.link == rID2 }!
        t2 = max(t2 + 10, haAfterTimeout.dueMs)
        let afterTimeoutCtrls = rx2.sendRaw(.fired(epoch: epR2, haAfterTimeout), at: t2).sentControls(for: rID2)
        XCTAssertEqual(afterTimeoutCtrls.count, 1, "No retry after confirmation deadline expires")

        // --- Part 5: Never retry across link replacement! ---
        var (_, rx3, _, rID3, _, epR3, t3) = makeConnectedPair(startMs: 90_000)
        t3 += 20
        _ = rx3.sendRaw(.requestMute(true), at: t3)
        XCTAssertEqual(rx3.machine.pendingMuteRequest?.linkID, rID3)

        // Stage replacement link rID4 on rx3 and promote it via packets (closing rID3).
        let rID4 = UUID()
        let ticket4 = UUID()
        t3 += 10
        _ = rx3.sendRaw(
            .offer(
                id: rID4,
                ticket: ticket4,
                peer: TestFixtures.peerID,
                revision: TestFixtures.revision1,
                session: UUID(),
                boundary: TestFixtures.receiverBoundary,
                sdp: TestFixtures.offerSDP
            ),
            at: t3
        )
        _ = rx3.sendRaw(.link(epoch: epR3, id: rID4, .created(.success(()))), at: t3 + 5)
        _ = rx3.sendRaw(.link(epoch: epR3, id: rID4, .answerReady(ticket: ticket4, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP))), at: t3 + 10)
        _ = rx3.sendRaw(.replied(id: rID4, ticket: ticket4, .success(())), at: t3 + 15)
        _ = rx3.sendRaw(.link(epoch: epR3, id: rID4, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)), at: t3 + 20)
        _ = rx3.sendRaw(.link(epoch: epR3, id: rID4, .channelOpen), at: t3 + 25)
        _ = rx3.sendRaw(.link(epoch: epR3, id: rID4, .control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0))), at: t3 + 30)
        let replaceEff = rx3.sendRaw(.link(epoch: epR3, id: rID4, .packets(5)), at: t3 + 35)
        XCTAssertEqual(rx3.machine.state.active?.id, rID4)
        XCTAssertNil(rx3.machine.pendingMuteRequest, "Replacing link must clear old link's pendingMuteRequest")
        let replaceControls = replaceEff.sentControls(for: rID4)
        XCTAssertEqual(replaceControls.count, 1, "Replacement link's selected health must NEVER carry old link's pending Mute")
        if case .health(_, _, _, selected: true, _) = replaceControls[0] {
        } else {
            XCTFail("Expected only selected health on replacement link, got \(replaceControls)")
        }
        let haReplaced = rx3.machine.state.alarms.first { $0.kind == .health && $0.link == rID4 }!
        let replacedHealthCtrls = rx3.sendRaw(.fired(epoch: epR3, haReplaced), at: haReplaced.dueMs).sentControls(for: rID4)
        XCTAssertEqual(replacedHealthCtrls.count, 1, "Replacement link periodic health must NEVER retry old link's Mute")
    }

    func testUnmuteRefusedWhileCapturePausedOrOutputUnavailableAndRecoversWhenCauseEnds() {
        var (_, receiver, _, rID, _, epR, t) = makeConnectedPair(startMs: 120_000)
        var seq: UInt64 = (receiver.machine.state.active?.seen ?? 0) + 1
        var rxPkts: UInt64 = (receiver.machine.state.active?.rx ?? 0) + 10

        // Start confirmed muted on a live receiving link with running output.
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: "running", muted: true, muteRev: 1))), at: t)
        seq += 1
        XCTAssertTrue(receiver.machine.canRequestMute)
        XCTAssertTrue(receiver.machine.canRequestUnmute)
        XCTAssertTrue(receiver.machine.canRequestMute(desiredMuted: false))

        // 1. Every known pause state refuses Unmute while keeping Mute enabled.
        for pauseName in ["interrupted", "starting", "recovering", "noInputAvailable", "microphoneCoveredOrMuted", "needsForeground"] {
            t += 20
            _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: pauseName, muted: true, muteRev: 1))), at: t)
            seq += 1
            XCTAssertEqual(receiver.machine.state.active?.phase, .paused, "Expected paused for \(pauseName)")
            XCTAssertTrue(receiver.machine.canRequestMute, "Mute must stay allowed during \(pauseName)")
            XCTAssertFalse(receiver.machine.canRequestUnmute, "Unmute must be refused during \(pauseName)")
            XCTAssertTrue(receiver.sendRaw(.requestMute(false), at: t + 5).isEmpty, "Unmute during \(pauseName) must emit nothing")
            XCTAssertNil(receiver.machine.pendingMuteRequest)

            // Mute while paused & unmuted must still succeed.
            t += 10
            _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: pauseName, muted: false, muteRev: 2))), at: t)
            seq += 1
            let muteEff = receiver.sendRaw(.requestMute(true), at: t + 5)
            XCTAssertTrue(
                muteEff.sentControls(for: rID).contains { if case .muteRequest(_, _, muted: true, _) = $0 { return true }; return false },
                "Mute must stay allowed while paused (\(pauseName))"
            )
            // Confirm mute back to rev 1/3 to clear pending before next case.
            t += 10
            _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: pauseName, muted: true, muteRev: 3))), at: t)
            seq += 1
            XCTAssertNil(receiver.machine.pendingMuteRequest)
        }

        // Cause ends: capture resumes to running + fresh RTP packet -> Unmute re-enables immediately!
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: "running", muted: true, muteRev: 3))), at: t)
        seq += 1
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(rxPkts)), at: t + 5)
        rxPkts += 10
        XCTAssertEqual(receiver.machine.state.active?.phase, .receiving)
        XCTAssertTrue(receiver.machine.canRequestUnmute)
        let unmuteAfterPauseEff = receiver.sendRaw(.requestMute(false), at: t + 10)
        XCTAssertTrue(
            unmuteAfterPauseEff.sentControls(for: rID).contains { if case .muteRequest(_, _, muted: false, muteRev: 3) = $0 { return true }; return false }
        )
        // Confirm unmute then mute again (rev 5) for output-unavailable checks.
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: "running", muted: false, muteRev: 4))), at: t)
        seq += 1
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: "running", muted: true, muteRev: 5))), at: t + 5)
        seq += 1

        // 2. Every unavailable OutputState refuses Unmute while keeping Mute enabled.
        for badOutput: OutputState in [.deviceMissing, .failed("output err"), .starting, .stopped] {
            t += 20
            _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(rxPkts)), at: t)
            rxPkts += 10
            let outTok = receiver.machine.state.outputToken
            _ = receiver.sendRaw(.output(token: outTok, badOutput), at: t)
            XCTAssertTrue(receiver.machine.canRequestMute, "Mute must stay allowed when output is \(badOutput)")
            XCTAssertFalse(receiver.machine.canRequestUnmute, "Unmute must be refused when output is \(badOutput)")
            XCTAssertTrue(receiver.sendRaw(.requestMute(false), at: t + 5).isEmpty, "Unmute when output is \(badOutput) must emit nothing")
            XCTAssertNil(receiver.machine.pendingMuteRequest)

            // Mute while output unavailable must still work.
            let muteEff = receiver.sendRaw(.requestMute(true), at: t + 10)
            XCTAssertTrue(
                muteEff.sentControls(for: rID).contains { if case .muteRequest(_, _, muted: true, _) = $0 { return true }; return false },
                "Mute must stay allowed when output is \(badOutput)"
            )
            t += 15
            _ = receiver.sendRaw(.link(epoch: epR, id: rID, .control(.state(seq: seq, ack: 1, capture: "running", muted: true, muteRev: 6 + seq))), at: t)
            seq += 1
            XCTAssertNil(receiver.machine.pendingMuteRequest)
        }

        // Cause ends: output returns to .running -> Unmute re-enables immediately!
        t += 20
        _ = receiver.sendRaw(.link(epoch: epR, id: rID, .packets(rxPkts)), at: t)
        let outTok = receiver.machine.state.outputToken
        _ = receiver.sendRaw(.output(token: outTok, .running), at: t)
        XCTAssertTrue(receiver.machine.canRequestUnmute)
        let unmuteAfterOutputEff = receiver.sendRaw(.requestMute(false), at: t + 5)
        XCTAssertTrue(
            unmuteAfterOutputEff.sentControls(for: rID).contains { if case .muteRequest(_, _, muted: false, _) = $0 { return true }; return false }
        )
    }
}
