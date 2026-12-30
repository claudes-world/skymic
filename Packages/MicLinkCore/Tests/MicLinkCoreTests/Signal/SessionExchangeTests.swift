// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class SessionExchangeTests: XCTestCase {
    private func makeID(_ byte: UInt8) throws -> DeviceID {
        try XCTUnwrap(DeviceID(bytes: Array(repeating: byte, count: 16)))
    }

    private func makePeer(
        id: DeviceID,
        keyByte: UInt8,
        name: String = "Peer",
        endpoint: String? = nil,
        revision: UUID = UUID()
    ) throws -> PeerRecord {
        try XCTUnwrap(
            PeerRecord(
                id: id,
                revision: revision,
                name: name,
                key: Data(repeating: keyByte, count: 32),
                endpoint: endpoint
            )
        )
    }

    private func runHelloAndChallenge(
        initiator: inout SessionInitiator,
        responder: inout SessionResponder,
        nowMs: UInt64 = 1_000,
        wallNow: Date
    ) throws {
        _ = responder.begin(nowMs: nowMs)
        guard case let .sendHello(helloBytes, _) = try initiator.start(nowMs: nowMs) else {
            throw SignalFailure.malformed
        }
        guard case let .sendChallenge(challengeBytes, _) = responder.receiveHello(rawFrame: helloBytes, nowMs: nowMs + 10, wallNow: wallNow) else {
            throw SignalFailure.malformed
        }
        XCTAssertEqual(initiator.receiveChallenge(rawFrame: challengeBytes, nowMs: nowMs + 20), .readyForOffer)
    }

    func testSDPMax65485AndMaxPlusOne65486AndMinZero() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x10)
        let idR = try makeID(0x20)
        let recR = try makePeer(id: idI, keyByte: 0xAA, name: "iPad")
        let recI = try makePeer(id: idR, keyByte: 0xAA, name: "Mac", endpoint: "100.64.0.1:47611")
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())

        // Exact max SDP = 65485 bytes succeeds for BOTH Offer and Answer!
        let maxSDP = Data(repeating: 0x61, count: Timing.maxSDPBytes) // 65485 'a's
        let maxAnsSDP = Data(repeating: 0x62, count: Timing.maxSDPBytes)
        let session = try WireUUID.randomV4()

        var si = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: 1))
        var sr = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 40))
        try runHelloAndChallenge(initiator: &si, responder: &sr, wallNow: clock.now)

        guard case let .sendOffer(offerBytes, _) = si.buildOffer(session: session, sdp: maxSDP, nowMs: 1_030) else {
            return XCTFail("Expected max-size Offer to encode")
        }
        // Frame length = 4 + 65536 = 65540 exact!
        XCTAssertEqual(offerBytes.count, 4 + Timing.maxFrameLength)

        guard case let .admitted(adm) = sr.receiveOffer(rawFrame: offerBytes, nowMs: 1_040, wallNow: clock.now) else {
            return XCTFail("Expected max-size Offer to admit")
        }
        XCTAssertEqual(adm.sdp, maxSDP)

        guard case let .sendAnswer(answerBytes) = sr.commitAnswer(sdp: maxAnsSDP) else {
            return XCTFail("Expected max-size Answer to commit")
        }
        XCTAssertEqual(answerBytes.count, 4 + Timing.maxFrameLength)
        XCTAssertEqual(si.receiveReply(rawFrame: answerBytes, nowMs: 1_050), .answer(session: session, sdp: maxAnsSDP, revision: recI.revision))

        // Max + 1 = 65486 bytes and empty 0 bytes MUST fail on both Offer and Answer!
        let overSDP = Data(repeating: 0x61, count: Timing.maxSDPBytes + 1)
        XCTAssertThrowsError(try AuthenticatedSDPMessage(session: session, sdp: overSDP))
        XCTAssertThrowsError(try AuthenticatedSDPMessage(session: session, sdp: Data()))

        var si2 = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: 80))
        var sr2 = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 120))
        try runHelloAndChallenge(initiator: &si2, responder: &sr2, wallNow: clock.now)
        XCTAssertEqual(si2.buildOffer(session: session, sdp: overSDP, nowMs: 2_030), .failed(.malformed))
    }

    func testHelloUnsupportedVersionUnknownIDAndRejectPlainPreservesCredentials() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x10)
        let idUnknown = try makeID(0x99)
        let idR = try makeID(0x20)
        let recR = try makePeer(id: idI, keyByte: 0xAA)
        let recI = try makePeer(id: idR, keyByte: 0xAA, endpoint: "100.64.0.1:47611")
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())
        let storeI = InMemoryPairingStore(active: [recI], now: clock.provider())

        // Unsupported Hello version (0x01 old v1 and 0x03 future) -> RejectPlain(2 version)
        var sr1 = SessionResponder(localID: idR, store: storeR)
        _ = sr1.begin(nowMs: 1_000)
        var badVerBody = Data([0x01])
        badVerBody.append(contentsOf: idI.bytes)
        badVerBody.append(Data(repeating: 1, count: 16))
        let badVerFrame = try FrameCodec.encode(type: .hello, body: badVerBody)
        let resVer = sr1.receiveHello(rawFrame: badVerFrame, nowMs: 1_010, wallNow: clock.now)
        guard case let .rejectPlain(verReason, verBytes) = resVer else {
            return XCTFail("Expected RejectPlain(.version), got \(resVer)")
        }
        XCTAssertEqual(verReason, .version)

        // Unknown idI -> RejectPlain(1 notRecognised)
        var sr2 = SessionResponder(localID: idR, store: storeR)
        _ = sr2.begin(nowMs: 1_000)
        let unknownHello = try HelloMessage(idI: idUnknown, clientNonce: Data(repeating: 2, count: 16)).encodeFrame()
        let resUnk = sr2.receiveHello(rawFrame: unknownHello, nowMs: 1_010, wallNow: clock.now)
        guard case let .rejectPlain(unkReason, unkBytes) = resUnk else {
            return XCTFail("Expected RejectPlain(.notRecognised), got \(resUnk)")
        }
        XCTAssertEqual(unkReason, .notRecognised)

        // Initiator handles RejectPlain(1/2/4) and NEVER removes credentials!
        for (plainBytes, expectedFailure) in [
            (verBytes, SignalFailure.plainVersion),
            (unkBytes, SignalFailure.notRecognised),
            (try RejectPlainMessage(reason: .busy).encodeFrame(), SignalFailure.plainBusy),
        ] {
            var si = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: 3))
            _ = try si.start(nowMs: 1_000)
            XCTAssertEqual(si.receiveChallenge(rawFrame: plainBytes, nowMs: 1_010), .failed(expectedFailure))
            XCTAssertEqual(try storeI.load().active.map(\.revision), [recI.revision])
        }
    }

    func testReplayProtectionAcrossAndWithinConnections() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x10)
        let idR = try makeID(0x20)
        let recR = try makePeer(id: idI, keyByte: 0xAA)
        let recI = try makePeer(id: idR, keyByte: 0xAA, endpoint: "100.64.0.1:47611")
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())
        let challenges = ChallengeRegistry()
        let session = try WireUUID.randomV4()
        let sdp = Data("v=0\r\ns=-\r\n".utf8)

        // Exchange 1 succeeds
        var si1 = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: 10))
        var sr1 = SessionResponder(localID: idR, store: storeR, challenges: challenges, random: SequenceRandomSource(start: 50))
        _ = sr1.begin(nowMs: 1_000)
        guard case let .sendHello(hello1, _) = try si1.start(nowMs: 1_000),
              case let .sendChallenge(chal1, _) = sr1.receiveHello(rawFrame: hello1, nowMs: 1_010, wallNow: clock.now) else {
            return XCTFail()
        }
        XCTAssertEqual(si1.receiveChallenge(rawFrame: chal1, nowMs: 1_020), .readyForOffer)
        guard case let .sendOffer(offer1, _) = si1.buildOffer(session: session, sdp: sdp, nowMs: 1_030) else {
            return XCTFail()
        }
        guard case .admitted = sr1.receiveOffer(rawFrame: offer1, nowMs: 1_040, wallNow: clock.now) else {
            return XCTFail()
        }
        guard case let .sendAnswer(answer1) = sr1.commitAnswer(sdp: sdp) else {
            return XCTFail()
        }
        XCTAssertEqual(si1.receiveReply(rawFrame: answer1, nowMs: 1_050), .answer(session: session, sdp: sdp, revision: recI.revision))

        // Replay 1: duplicate Offer on same responder rejected
        XCTAssertEqual(sr1.receiveOffer(rawFrame: offer1, nowMs: 1_060, wallNow: clock.now), .close(.malformed))
        // Replay 2: duplicate Answer on same initiator rejected
        XCTAssertEqual(si1.receiveReply(rawFrame: answer1, nowMs: 1_060), .failed(.malformed))

        // Replay 3: replaying old Offer1 on a NEW connection (fresh challenge S2 != S1) -> badTag, silent close!
        var sr2 = SessionResponder(localID: idR, store: storeR, challenges: challenges, random: SequenceRandomSource(start: 90))
        _ = sr2.begin(nowMs: 2_000)
        guard case .sendChallenge = sr2.receiveHello(rawFrame: hello1, nowMs: 2_010, wallNow: clock.now) else {
            return XCTFail()
        }
        XCTAssertEqual(sr2.receiveOffer(rawFrame: offer1, nowMs: 2_020, wallNow: clock.now), .close(.badTag))

        // Replay 4: replaying old Answer1 onto a NEW SessionInitiator -> badTag!
        var si2 = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: 130))
        var sr3 = SessionResponder(localID: idR, store: storeR, challenges: challenges, random: SequenceRandomSource(start: 170))
        try runHelloAndChallenge(initiator: &si2, responder: &sr3, nowMs: 3_000, wallNow: clock.now)
        _ = si2.buildOffer(session: session, sdp: sdp, nowMs: 3_030)
        XCTAssertEqual(si2.receiveReply(rawFrame: answer1, nowMs: 3_040), .failed(.badTag))

        // Replay 5: ChallengeRegistry refuses duplicate nonce S even with a stuck RNG!
        // Supply 9 identical nonce chunks plus a 10th distinct chunk:
        // 1st issue consumes chunk 1, 2nd issue retries 8 times (chunks 2...9) and throws .duplicateChallenge,
        // and the next bytes are chunk 10 (proving exactly 8 retries occurred).
        let repeatedNonce = Data(repeating: 0xEE, count: 16)
        let freshNonce = Data(repeating: 0xFF, count: 16)
        let stuck = QueueRandomSource(chunks: Array(repeating: repeatedNonce, count: 9) + [freshNonce])
        let reg = ChallengeRegistry()
        let issued = try reg.issue(using: stuck)
        XCTAssertEqual(issued, repeatedNonce)
        XCTAssertTrue(reg.consume(issued))
        XCTAssertFalse(reg.consume(issued)) // single-use!
        XCTAssertThrowsError(try reg.issue(using: stuck)) { err in
            XCTAssertEqual(err as? ChallengeRegistryError, .duplicateChallenge)
        }
        XCTAssertEqual(try stuck.bytes(count: 16), freshNonce)
    }

    func testForgedRepliesSignedRejectWrongIdRAndSessionMismatch() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x10)
        let idR = try makeID(0x20)
        let wrongIdR = try makeID(0x21)
        let recR = try makePeer(id: idI, keyByte: 0xAA)
        let recI = try makePeer(id: idR, keyByte: 0xAA, endpoint: "100.64.0.1:47611")
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())
        let session = try WireUUID.randomV4()
        let otherSession = try WireUUID.randomV4()
        let sdp = Data("v=0\r\ns=-\r\n".utf8)

        // 1. Wrong idR in Challenge is rejected by pinned initiator
        var siWrongR = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: 1))
        _ = try siWrongR.start(nowMs: 1_000)
        let badChallenge = try ChallengeMessage(idR: wrongIdR, serverNonce: Data(repeating: 7, count: 16)).encodeFrame()
        XCTAssertEqual(siWrongR.receiveChallenge(rawFrame: badChallenge, nowMs: 1_010), .failed(.malformed))

        // 2. Forged Answer (flipped tag bit, flipped SDP bit, flipped session bit) -> .badTag
        for tamperOffset in [5, 22, 40] {
            var si = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: UInt8(tamperOffset)))
            var sr = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: UInt8(tamperOffset + 50)))
            try runHelloAndChallenge(initiator: &si, responder: &sr, wallNow: clock.now)
            guard case let .sendOffer(ob, _) = si.buildOffer(session: session, sdp: sdp, nowMs: 1_030),
                  case .admitted = sr.receiveOffer(rawFrame: ob, nowMs: 1_040, wallNow: clock.now),
                  case let .sendAnswer(ab) = sr.commitAnswer(sdp: sdp) else { return XCTFail() }
            var forged = ab
            forged[min(tamperOffset, forged.count - 1)] ^= 0x01
            XCTAssertEqual(si.receiveReply(rawFrame: forged, nowMs: 1_050), .failed(.badTag))
        }

        // 3. Valid signed Reject (busy, noCandidate, internalError) & forged Reject -> .badTag
        for reason in SessionRejectReason.allCases {
            var si = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: reason.rawValue))
            var sr = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: reason.rawValue + 30))
            try runHelloAndChallenge(initiator: &si, responder: &sr, wallNow: clock.now)
            guard case let .sendOffer(ob, _) = si.buildOffer(session: session, sdp: sdp, nowMs: 1_030),
                  case .admitted = sr.receiveOffer(rawFrame: ob, nowMs: 1_040, wallNow: clock.now),
                  case let .sendReject(r, rb) = sr.commitReject(reason: reason) else { return XCTFail() }
            XCTAssertEqual(r, reason)

            // Tampered signed Reject -> .badTag
            var forgedRej = rb
            forgedRej[forgedRej.count - 1] ^= 0x01
            var siForged = si
            XCTAssertEqual(siForged.receiveReply(rawFrame: forgedRej, nowMs: 1_050), .failed(.badTag))

            // Authentic signed Reject -> exact SignalFailure
            XCTAssertEqual(si.receiveReply(rawFrame: rb, nowMs: 1_050), .failed(reason.signalFailure))
        }

        // 4. Signed reply with mismatched session UUID (even if validly tagged under KRI) -> rejected as .malformed!
        let cNonce = Data(repeating: 0x31, count: 16)
        let sNonce = Data(repeating: 0x32, count: 16)
        var siMismatch = SessionInitiator(localID: idI, pinnedPeer: recI, random: QueueRandomSource(chunks: [cNonce]))
        _ = try siMismatch.start(nowMs: 1_000)
        let ch = try ChallengeMessage(idR: idR, serverNonce: sNonce).encodeFrame()
        XCTAssertEqual(siMismatch.receiveChallenge(rawFrame: ch, nowMs: 1_010), .readyForOffer)
        guard case let .sendOffer(ob, _) = siMismatch.buildOffer(session: session, sdp: sdp, nowMs: 1_020) else { return XCTFail() }
        let offerFrame = try FrameCodec.decodeSingle(ob)
        let offerHash = WireCrypto.sha256(offerFrame.body)
        let wrongSessBody = try AuthenticatedSDPMessage(session: otherSession, sdp: sdp).encodeBodyWithoutTag()
        let keys = try SessionKeys(pairingKey: recI.key)
        let validTagWrongSess = try keys.replyTag(
            frameType: .answer,
            idI: idI,
            idR: idR,
            clientNonce: cNonce,
            serverNonce: sNonce,
            offerBodyHash: offerHash,
            bodyWithoutTag: wrongSessBody
        )
        var ansBody = wrongSessBody
        ansBody.append(validTagWrongSess)
        let wrongSessAnswer = try FrameCodec.encode(type: .answer, body: ansBody)
        XCTAssertEqual(siMismatch.receiveReply(rawFrame: wrongSessAnswer, nowMs: 1_030), .failed(.malformed))
    }

    func testLostPairDonePromotedOnFirstOfferAndFailedPromotionDeniesAdmission() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x11)
        let idR = try makeID(0x22)
        let ep = try PairingEndpoint(host: "100.64.0.1", port: 47_611)
        let code = try PairingCode.parse("0123-4567-89AB")

        let priorActive = try makePeer(id: try makeID(0x77), keyByte: 0x01, name: "OldDevice")
        let storeR = InMemoryPairingStore(active: [priorActive], now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())

        // Run pairing up to PairConfirmR, then LOSE PairDone on the network!
        var pInit = PairingInitiator(localID: idI, localName: "NewPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 10))
        var pResp = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 60))
        _ = try pResp.issueCode(nowMs: 1_000, explicitCode: code)
        let exID = UUID()
        guard case let .sendFrame(ib, _) = pInit.start(nowMs: 1_000),
              case let .sendFrame(_, rb, waitInit) = pResp.admitConnection(exchangeID: exID, source: "100.64.0.2", rawFrame: ib, nowMs: 1_010).first,
              case let .sendFrame(ci, _) = pInit.receive(rawFrame: rb, nowMs: 1_020) else { return XCTFail() }
        let stageActions = pResp.receiveFrame(exchangeID: exID, waitToken: waitInit.token, rawFrame: ci, nowMs: 1_030, wallNow: clock.now)
        guard case let .stagedPending(_, pendingRev, _) = stageActions[0],
              case let .sendFrame(_, crBytes, waitR) = stageActions[1],
              case .completed = pInit.receive(rawFrame: crBytes, nowMs: 1_040) else { return XCTFail() }

        // PairDone is lost -> R's pairing wait expires, leaving priorActive active and pendingRev staged!
        _ = pResp.handleWaitTimeout(exchangeID: exID, waitToken: waitR.token, nowMs: waitR.deadlineMs)
        XCTAssertEqual(try storeR.load().active.map(\.revision), [priorActive.revision])
        XCTAssertEqual(try storeR.load().pending?.revision, pendingRev)

        let peerOnI = try XCTUnwrap(try storeI.load().active.first)
        let session = try WireUUID.randomV4()
        let sdp = Data("v=0\r\ns=-\r\n".utf8)

        // First attempt: promotion write FAILS -> leaves BOTH active & pending intact and denies admission!
        storeR.failNextWrite(.storageFailure("keychain write error"))
        var siFail = SessionInitiator(localID: idI, pinnedPeer: peerOnI, random: SequenceRandomSource(start: 100))
        var srFail = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 140))
        try runHelloAndChallenge(initiator: &siFail, responder: &srFail, nowMs: 10_000, wallNow: clock.now)
        guard case let .sendOffer(offerFail, _) = siFail.buildOffer(session: session, sdp: sdp, nowMs: 10_030) else { return XCTFail() }
        XCTAssertEqual(srFail.receiveOffer(rawFrame: offerFail, nowMs: 10_040, wallNow: clock.now), .close(.internalError))
        XCTAssertEqual(try storeR.load().active.map(\.revision), [priorActive.revision])
        XCTAssertEqual(try storeR.load().pending?.revision, pendingRev)

        // Second attempt: write succeeds -> first authenticated Offer promotes pendingRev atomically & invalidates priorActive!
        var siOk = SessionInitiator(localID: idI, pinnedPeer: peerOnI, random: SequenceRandomSource(start: 180))
        var srOk = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 220))
        try runHelloAndChallenge(initiator: &siOk, responder: &srOk, nowMs: 20_000, wallNow: clock.now)
        guard case let .sendOffer(offerOk, _) = siOk.buildOffer(session: session, sdp: sdp, nowMs: 20_030) else { return XCTFail() }
        guard case let .admitted(admission) = srOk.receiveOffer(rawFrame: offerOk, nowMs: 20_040, wallNow: clock.now) else {
            return XCTFail("Expected Offer under pending key to promote and admit")
        }
        XCTAssertTrue(admission.promotedFromPending)
        XCTAssertEqual(admission.revision, pendingRev)
        XCTAssertEqual(admission.invalidatedRevisions, [priorActive.revision])
        XCTAssertEqual(try storeR.load().active.map(\.revision), [pendingRev])
        XCTAssertNil(try storeR.load().pending)

        guard case let .sendAnswer(ansBytes) = srOk.commitAnswer(sdp: sdp) else { return XCTFail() }
        XCTAssertEqual(siOk.receiveReply(rawFrame: ansBytes, nowMs: 20_050), .answer(session: session, sdp: sdp, revision: peerOnI.revision))
    }

    func testSameIDReplacementTriesBothActiveAndPendingAndInvalidatesOldRevisionOnPromotion() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x42)
        let idR = try makeID(0x43)

        let activeRev1 = try makePeer(id: idI, keyByte: 0x11, name: "iPad")
        let pendingRev2 = try makePeer(id: idI, keyByte: 0x22, name: "iPad")
        let peerI1 = try makePeer(id: idR, keyByte: 0x11, name: "Mac", endpoint: "100.64.0.1:47611")
        let peerI2 = try makePeer(id: idR, keyByte: 0x22, name: "Mac", endpoint: "100.64.0.1:47611")

        let storeR = InMemoryPairingStore(
            active: [activeRev1],
            pending: pendingRev2,
            expiry: clock.now.addingTimeInterval(600),
            now: clock.provider()
        )
        let session = try WireUUID.randomV4()
        let sdp = Data("v=0\r\ns=-\r\n".utf8)

        // 1. Before promotion, Offer under active K1 succeeds under activeRev1 and leaves pendingRev2 pending!
        var si1 = SessionInitiator(localID: idI, pinnedPeer: peerI1, random: SequenceRandomSource(start: 1))
        var sr1 = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 30))
        try runHelloAndChallenge(initiator: &si1, responder: &sr1, nowMs: 1_000, wallNow: clock.now)
        guard case let .sendOffer(o1, _) = si1.buildOffer(session: session, sdp: sdp, nowMs: 1_030),
              case let .admitted(adm1) = sr1.receiveOffer(rawFrame: o1, nowMs: 1_040, wallNow: clock.now) else { return XCTFail() }
        XCTAssertFalse(adm1.promotedFromPending)
        XCTAssertEqual(adm1.revision, activeRev1.revision)
        XCTAssertEqual(try storeR.load().pending?.revision, pendingRev2.revision)

        // 2. Offer under pending K2 tries BOTH, matches pendingRev2, promotes it, and invalidates activeRev1!
        var si2 = SessionInitiator(localID: idI, pinnedPeer: peerI2, random: SequenceRandomSource(start: 60))
        var sr2 = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 90))
        try runHelloAndChallenge(initiator: &si2, responder: &sr2, nowMs: 2_000, wallNow: clock.now)
        guard case let .sendOffer(o2, _) = si2.buildOffer(session: session, sdp: sdp, nowMs: 2_030),
              case let .admitted(adm2) = sr2.receiveOffer(rawFrame: o2, nowMs: 2_040, wallNow: clock.now) else { return XCTFail() }
        XCTAssertTrue(adm2.promotedFromPending)
        XCTAssertEqual(adm2.revision, pendingRev2.revision)
        XCTAssertEqual(adm2.invalidatedRevisions, [activeRev1.revision])
        XCTAssertEqual(try storeR.load().active.map(\.revision), [pendingRev2.revision])
        XCTAssertNil(try storeR.load().pending)

        // 3. After promotion, old key K1 fails authentication (silent close .badTag)!
        var siOld = SessionInitiator(localID: idI, pinnedPeer: peerI1, random: SequenceRandomSource(start: 120))
        var srOld = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 150))
        try runHelloAndChallenge(initiator: &siOld, responder: &srOld, nowMs: 3_000, wallNow: clock.now)
        guard case let .sendOffer(oOld, _) = siOld.buildOffer(session: session, sdp: sdp, nowMs: 3_030) else { return XCTFail() }
        XCTAssertEqual(srOld.receiveOffer(rawFrame: oOld, nowMs: 3_040, wallNow: clock.now), .close(.badTag))
    }

    func testPendingExpiryBetweenHelloAndOfferYieldsRejectPlainNotRecognised() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x50)
        let idR = try makeID(0x51)
        let pendingOnly = try makePeer(id: idI, keyByte: 0x33)
        let peerI = try makePeer(id: idR, keyByte: 0x33, endpoint: "100.64.0.1:47611")

        let storeR = InMemoryPairingStore(
            active: [],
            pending: pendingOnly,
            expiry: clock.now.addingTimeInterval(5),
            now: clock.provider()
        )
        var si = SessionInitiator(localID: idI, pinnedPeer: peerI, random: SequenceRandomSource(start: 10))
        var sr = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 50))
        try runHelloAndChallenge(initiator: &si, responder: &sr, nowMs: 1_000, wallNow: clock.now)

        // Pending expires BEFORE Offer arrives -> no surviving matching key at Offer -> RejectPlain(1)!
        clock.advance(seconds: 5)
        let session = try WireUUID.randomV4()
        guard case let .sendOffer(offerBytes, _) = si.buildOffer(session: session, sdp: Data("v=0\r\n".utf8), nowMs: 1_500) else { return XCTFail() }
        let res = sr.receiveOffer(rawFrame: offerBytes, nowMs: 1_600, wallNow: clock.now)
        guard case let .rejectPlain(reason, plainBytes) = res else {
            return XCTFail("Expected RejectPlain(.notRecognised), got \(res)")
        }
        XCTAssertEqual(reason, .notRecognised)
        XCTAssertEqual(si.receiveReply(rawFrame: plainBytes, nowMs: 1_610), .failed(.notRecognised))
    }

    func testRevokeDuringAnswerAndSameIDReplacementDuringAnswerRefuseCommitWithRejectPlain1() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x60)
        let idR = try makeID(0x61)
        let session = try WireUUID.randomV4()
        let sdp = Data("v=0\r\ns=-\r\n".utf8)

        // Case A: Explicit revoke during Answer preparation -> commitAnswer refuses with RejectPlain(1)!
        do {
            let rev1 = try makePeer(id: idI, keyByte: 0x71)
            let peerI = try makePeer(id: idR, keyByte: 0x71, endpoint: "100.64.0.1:47611")
            let storeR = InMemoryPairingStore(active: [rev1], now: clock.provider())

            var si = SessionInitiator(localID: idI, pinnedPeer: peerI, random: SequenceRandomSource(start: 1))
            var sr = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 20))
            try runHelloAndChallenge(initiator: &si, responder: &sr, nowMs: 1_000, wallNow: clock.now)
            guard case let .sendOffer(ob, _) = si.buildOffer(session: session, sdp: sdp, nowMs: 1_030),
                  case .admitted = sr.receiveOffer(rawFrame: ob, nowMs: 1_040, wallNow: clock.now) else { return XCTFail() }

            // Revoke rev1 while Mac is gathering Answer!
            XCTAssertEqual(try storeR.remove(revision: rev1.revision, clearPending: true), .removed(activeRevision: nil))

            let commit = sr.commitAnswer(sdp: sdp)
            guard case let .rejectPlain(reason, plainBytes) = commit else {
                return XCTFail("Expected RejectPlain(.notRecognised) after revoke during answer, got \(commit)")
            }
            XCTAssertEqual(reason, .notRecognised)
            XCTAssertEqual(si.receiveReply(rawFrame: plainBytes, nowMs: 1_050), .failed(.notRecognised))
        }

        // Case B: Same-ID replacement promoted during Answer preparation -> rev1 no longer active -> RejectPlain(1)!
        do {
            let rev1 = try makePeer(id: idI, keyByte: 0x81)
            let rev2SameID = try makePeer(id: idI, keyByte: 0x82)
            let peerI = try makePeer(id: idR, keyByte: 0x81, endpoint: "100.64.0.1:47611")
            let storeR = InMemoryPairingStore(active: [rev1], now: clock.provider())

            var si = SessionInitiator(localID: idI, pinnedPeer: peerI, random: SequenceRandomSource(start: 40))
            var sr = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 60))
            try runHelloAndChallenge(initiator: &si, responder: &sr, nowMs: 2_000, wallNow: clock.now)
            guard case let .sendOffer(ob, _) = si.buildOffer(session: session, sdp: sdp, nowMs: 2_030),
                  case .admitted = sr.receiveOffer(rawFrame: ob, nowMs: 2_040, wallNow: clock.now) else { return XCTFail() }

            // Same-ID replacement completes while Answer is in flight!
            try storeR.stage(rev2SameID, expires: clock.now.addingTimeInterval(600))
            _ = try storeR.promote(pendingRevision: rev2SameID.revision, now: clock.now)

            let commit = sr.commitAnswer(sdp: sdp)
            guard case let .rejectPlain(reason, _) = commit else {
                return XCTFail("Expected RejectPlain(.notRecognised) after same-ID replacement during answer, got \(commit)")
            }
            XCTAssertEqual(reason, .notRecognised)
        }

        // Case C: Revoke during Answer also blocks commitReject (never signs with revoked key)!
        do {
            let rev1 = try makePeer(id: idI, keyByte: 0x91)
            let peerI = try makePeer(id: idR, keyByte: 0x91, endpoint: "100.64.0.1:47611")
            let storeR = InMemoryPairingStore(active: [rev1], now: clock.provider())

            var si = SessionInitiator(localID: idI, pinnedPeer: peerI, random: SequenceRandomSource(start: 80))
            var sr = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 100))
            try runHelloAndChallenge(initiator: &si, responder: &sr, nowMs: 3_000, wallNow: clock.now)
            guard case let .sendOffer(ob, _) = si.buildOffer(session: session, sdp: sdp, nowMs: 3_030),
                  case .admitted = sr.receiveOffer(rawFrame: ob, nowMs: 3_040, wallNow: clock.now) else { return XCTFail() }

            XCTAssertEqual(try storeR.remove(revision: rev1.revision, clearPending: true), .removed(activeRevision: nil))
            guard case let .rejectPlain(reason, _) = sr.commitReject(reason: .noCandidate) else {
                return XCTFail("Expected RejectPlain(.notRecognised) on commitReject after revoke")
            }
            XCTAssertEqual(reason, .notRecognised)
        }
    }

    func testFrameWaitTimeoutsAndStaleWaitTokens() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x70)
        let idR = try makeID(0x71)
        let recR = try makePeer(id: idI, keyByte: 0xAA)
        let recI = try makePeer(id: idR, keyByte: 0xAA, endpoint: "100.64.0.1:47611")
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())

        // Initiator 5 s wait expires even after partial reads in FrameReader
        var si = SessionInitiator(localID: idI, pinnedPeer: recI)
        guard case let .sendHello(_, wait) = try si.start(nowMs: 1_000) else { return XCTFail() }
        XCTAssertEqual(wait.deadlineMs, 1_000 + Timing.frameWaitTimeoutMs)

        var reader = FrameReader()
        try reader.append(Data([0x00, 0x00, 0x00, 0x21, 0x11, 0x01])) // partial Challenge
        XCTAssertNil(try reader.nextFrame())
        XCTAssertTrue(reader.hasBufferedBytes)

        // Wrong token or early time does not expire
        XCTAssertFalse(si.handleWaitTimeout(token: wait.token + 1, nowMs: wait.deadlineMs))
        XCTAssertFalse(si.handleWaitTimeout(token: wait.token, nowMs: wait.deadlineMs - 1))
        // At exact deadline expires and closes
        XCTAssertTrue(si.handleWaitTimeout(token: wait.token, nowMs: wait.deadlineMs))
        XCTAssertEqual(si.phase, .failed(.timeout))

        // Responder 5 s wait expires and consumes issued challenge nonce
        let reg = ChallengeRegistry()
        let sNonce = Data(repeating: 0x44, count: 16)
        var sr = SessionResponder(localID: idR, store: storeR, challenges: reg, random: QueueRandomSource(chunks: [sNonce]))
        _ = sr.begin(nowMs: 2_000)
        let helloBytes = try HelloMessage(idI: idI, clientNonce: Data(repeating: 0x43, count: 16)).encodeFrame()
        guard case let .sendChallenge(_, waitOffer) = sr.receiveHello(rawFrame: helloBytes, nowMs: 2_010, wallNow: clock.now) else {
            return XCTFail()
        }
        XCTAssertFalse(sr.handleWaitTimeout(token: waitOffer.token + 1, nowMs: waitOffer.deadlineMs))
        XCTAssertTrue(sr.handleWaitTimeout(token: waitOffer.token, nowMs: waitOffer.deadlineMs))
        XCTAssertEqual(sr.phase, .closed)
        // Challenge S was consumed on timeout so it cannot be reused
        XCTAssertFalse(reg.consume(sNonce))
    }

    func testTagVerificationRunsBeforeSDPParsingAndRejectsWrongOrderTrailingBytes() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x81)
        let idR = try makeID(0x82)
        let recR = try makePeer(id: idI, keyByte: 0xAA)
        let recI = try makePeer(id: idR, keyByte: 0xAA, endpoint: "100.64.0.1:47611")
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())
        let session = try WireUUID.randomV4()

        // 1. Offer with invalid UTF-8 SDP + forged tag MUST fail with .badTag (tag verified BEFORE SDP parsing!)
        var si1 = SessionInitiator(localID: idI, pinnedPeer: recI, random: SequenceRandomSource(start: 1))
        var sr1 = SessionResponder(localID: idR, store: storeR, random: SequenceRandomSource(start: 20))
        try runHelloAndChallenge(initiator: &si1, responder: &sr1, nowMs: 1_000, wallNow: clock.now)

        var badUTF8Body = ByteWriter()
        try badUTF8Body.writeUUID(session, requireV4: true)
        try badUTF8Body.writeLP(Data([0xED, 0xA0, 0x80])) // invalid UTF-8 lone surrogate
        badUTF8Body.writeBytes(Data(repeating: 0xFF, count: 32)) // forged tag
        let badOfferFrame = try FrameCodec.encode(type: .offer, body: badUTF8Body.data)
        XCTAssertEqual(sr1.receiveOffer(rawFrame: badOfferFrame, nowMs: 1_040, wallNow: clock.now), .close(.badTag))

        // 2. Answer with invalid UTF-8 SDP + forged tag MUST fail with .badTag on initiator!
        _ = si1.buildOffer(session: session, sdp: Data("v=0\r\n".utf8), nowMs: 1_030)
        let badAnswerFrame = try FrameCodec.encode(type: .answer, body: badUTF8Body.data)
        XCTAssertEqual(si1.receiveReply(rawFrame: badAnswerFrame, nowMs: 1_040), .failed(.badTag))

        // 3. Trailing body bytes in Hello and Challenge rejected
        var trailingHello = try HelloMessage(idI: idI, clientNonce: Data(repeating: 1, count: 16)).encodeBody()
        trailingHello.append(0x00)
        let trailingHelloFrame = try FrameCodec.encode(type: .hello, body: trailingHello)
        var sr2 = SessionResponder(localID: idR, store: storeR)
        _ = sr2.begin(nowMs: 2_000)
        XCTAssertEqual(sr2.receiveHello(rawFrame: trailingHelloFrame, nowMs: 2_010, wallNow: clock.now), .close(.malformed))

        var trailingChal = try ChallengeMessage(idR: idR, serverNonce: Data(repeating: 2, count: 16)).encodeBody()
        trailingChal.append(0x00)
        let trailingChalFrame = try FrameCodec.encode(type: .challenge, body: trailingChal)
        var si2 = SessionInitiator(localID: idI, pinnedPeer: recI)
        _ = try si2.start(nowMs: 2_000)
        XCTAssertEqual(si2.receiveChallenge(rawFrame: trailingChalFrame, nowMs: 2_010), .failed(.malformed))

        // 4. Wrong direction / out-of-order frames rejected
        var sr3 = SessionResponder(localID: idR, store: storeR)
        _ = sr3.begin(nowMs: 3_000)
        let wrongDirChal = try ChallengeMessage(idR: idR, serverNonce: Data(repeating: 3, count: 16)).encodeFrame()
        XCTAssertEqual(sr3.receiveHello(rawFrame: wrongDirChal, nowMs: 3_010, wallNow: clock.now), .close(.malformed))
    }

    func testDuplicateHelloWhileAwaitingOfferConsumesOutstandingChallenge() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x83)
        let idR = try makeID(0x84)
        let recR = try makePeer(id: idI, keyByte: 0xAA)
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())
        let helloBytes = try HelloMessage(idI: idI, clientNonce: Data(repeating: 0x11, count: 16)).encodeFrame()

        // Case 1: Duplicate valid Hello while awaiting Offer closes responder AND consumes the challenge.
        do {
            let reg = ChallengeRegistry()
            let sNonce = Data(repeating: 0x55, count: 16)
            var sr = SessionResponder(localID: idR, store: storeR, challenges: reg, random: QueueRandomSource(chunks: [sNonce]))
            _ = sr.begin(nowMs: 1_000)
            guard case .sendChallenge = sr.receiveHello(rawFrame: helloBytes, nowMs: 1_010, wallNow: clock.now) else {
                return XCTFail("Expected Challenge")
            }
            XCTAssertEqual(sr.phase, .awaitingOffer)

            XCTAssertEqual(sr.receiveHello(rawFrame: helloBytes, nowMs: 1_020, wallNow: clock.now), .close(.malformed))
            XCTAssertEqual(sr.phase, .closed)
            XCTAssertNil(sr.activeWait)
            // Challenge must already be consumed — NOT leaked!
            XCTAssertFalse(reg.consume(sNonce))
            // Subsequent close() is safe and idempotent.
            sr.close()
            XCTAssertEqual(sr.phase, .closed)
        }

        // Case 2: Malformed raw frame passed to receiveHello while awaiting Offer also consumes the challenge.
        do {
            let reg = ChallengeRegistry()
            let sNonce = Data(repeating: 0x56, count: 16)
            var sr = SessionResponder(localID: idR, store: storeR, challenges: reg, random: QueueRandomSource(chunks: [sNonce]))
            _ = sr.begin(nowMs: 2_000)
            guard case .sendChallenge = sr.receiveHello(rawFrame: helloBytes, nowMs: 2_010, wallNow: clock.now) else {
                return XCTFail("Expected Challenge")
            }
            XCTAssertEqual(sr.receiveHello(rawFrame: Data([0x00, 0x00, 0x00, 0x00]), nowMs: 2_020, wallNow: clock.now), .close(.malformed))
            XCTAssertEqual(sr.phase, .closed)
            XCTAssertFalse(reg.consume(sNonce))
        }

        // Case 3: Out-of-order commitAnswer while awaiting Offer also consumes the challenge.
        do {
            let reg = ChallengeRegistry()
            let sNonce = Data(repeating: 0x57, count: 16)
            var sr = SessionResponder(localID: idR, store: storeR, challenges: reg, random: QueueRandomSource(chunks: [sNonce]))
            _ = sr.begin(nowMs: 3_000)
            guard case .sendChallenge = sr.receiveHello(rawFrame: helloBytes, nowMs: 3_010, wallNow: clock.now) else {
                return XCTFail("Expected Challenge")
            }
            XCTAssertEqual(sr.commitAnswer(sdp: Data("v=0\r\n".utf8)), .close(.malformed))
            XCTAssertEqual(sr.phase, .closed)
            XCTAssertFalse(reg.consume(sNonce))
        }
    }

    // MARK: - Protocol v2 Session & Control Version Refusal (Real v1 Responder/Decoder Tested in Tools/v1-interop-check.py)

    func testProtocolV2RefusesV1HelloAndSurfacesUpdateMessageOnVersionReject() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x71)
        let idR = try makeID(0x72)
        let recR = try makePeer(id: idI, keyByte: 0xAB)
        let recI = try makePeer(id: idR, keyByte: 0xAB, endpoint: "100.64.0.1:47611")
        let storeR = InMemoryPairingStore(active: [recR], now: clock.provider())

        // Direction 1: Raw protocol v1 Hello wire frame (version byte 0x01) -> New v2 SessionResponder refuses with RejectPlain(.version).
        var v1HelloBody = Data([0x01])
        v1HelloBody.append(contentsOf: idI.bytes)
        v1HelloBody.append(Data(repeating: 0x31, count: 16))
        let oldV1Hello = try FrameCodec.encode(type: .hello, body: v1HelloBody)

        var newV2Responder = SessionResponder(localID: idR, store: storeR)
        _ = newV2Responder.begin(nowMs: 1_000)
        let respResult = newV2Responder.receiveHello(rawFrame: oldV1Hello, nowMs: 1_010, wallNow: clock.now)
        guard case let .rejectPlain(reason1, rejectFrame1) = respResult else {
            return XCTFail("New v2 Mac must refuse old v1 Hello with RejectPlain(.version), got \(respResult)")
        }
        XCTAssertEqual(reason1, .version)
        XCTAssertEqual(newV2Responder.phase, .closed)
        let decodedReject1 = try RejectPlainMessage.decode(try FrameCodec.decodeSingle(rejectFrame1))
        XCTAssertEqual(decodedReject1.reason, .version)
        XCTAssertEqual(decodedReject1.reason.signalFailure, .plainVersion)

        // Direction 2: New v2 SessionInitiator emits version byte 0x02 and surfaces "Update SkyMic on both devices"
        // when refused with RejectPlain(.version) (full live exchange against unmodified commit 41e2ac4 runs in Tools/v1-interop-check.py).
        var newV2Initiator = SessionInitiator(
            localID: idI,
            pinnedPeer: recI,
            random: QueueRandomSource(chunks: [Data(repeating: 0x32, count: 16)])
        )
        guard case let .sendHello(newV2Hello, _) = try newV2Initiator.start(nowMs: 2_000) else {
            return XCTFail("Expected v2 Hello frame")
        }
        let parsedV2Frame = try FrameCodec.decodeSingle(newV2Hello)
        XCTAssertEqual(parsedV2Frame.body.first, 0x02)

        let rejectVersionFrame = try RejectPlainMessage(reason: .version).encodeFrame()
        XCTAssertEqual(
            newV2Initiator.receiveChallenge(rawFrame: rejectVersionFrame, nowMs: 2_010),
            .failed(.plainVersion)
        )
        var sender = SenderMachine()
        _ = sender.step(.credential(active: recI.revision), nowMs: 2_000, newID: UUID.init)
        _ = sender.step(.foreground(true), nowMs: 2_000, newID: UUID.init)
        _ = sender.step(.start(idR, revision: recI.revision), nowMs: 2_000, newID: UUID.init)
        let ep = sender.state.epoch
        _ = sender.step(.permission(ep, granted: true), nowMs: 2_010, newID: UUID.init)
        _ = sender.step(.capture(ep, .running), nowMs: 2_020, newID: UUID.init)
        let linkID = try XCTUnwrap(sender.state.staged?.id)
        _ = sender.step(.link(epoch: ep, id: linkID, .opened(.failure(.plainVersion))), nowMs: 2_030, newID: UUID.init)
        XCTAssertEqual(sender.state.message, "Update SkyMic on both devices")

        // v2 ControlCodec rejects raw v1 control JSON with .unsupportedVersion(1).
        let v2Codec = ControlCodec()
        let oldV1StateBytes = Data(#"{"v":1,"t":"state","seq":1,"ack":0,"capture":"running","muted":false}"#.utf8)
        XCTAssertThrowsError(try v2Codec.decode(oldV1StateBytes, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .unsupportedVersion(1))
        }
    }
}
