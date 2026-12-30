// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class VectorsTests: XCTestCase {
    private func loadVectorsJSON() throws -> [String: String] {
        // Walk up from .../Packages/MicLinkCore/Tests/MicLinkCoreTests/Signal/VectorsTests.swift to repo root.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 {
            url.deleteLastPathComponent()
        }
        let vectorsURL = url.appendingPathComponent("Tools/sigcheck/vectors.json")
        let data = try Data(contentsOf: vectorsURL)
        let decoded = try JSONSerialization.jsonObject(with: data) as? [String: String]
        return try XCTUnwrap(decoded, "Failed to parse Tools/sigcheck/vectors.json at \(vectorsURL.path)")
    }

    func testSwiftMatchesEverySingleFieldInVectorsJSONExactly() throws {
        let v = try loadVectorsJSON()
        XCTAssertEqual(v.count, 40, "Expected all 40 golden fields in Tools/sigcheck/vectors.json")

        let skI = Data(0..<32)
        let skR = Data(32..<64)
        let idI = try XCTUnwrap(DeviceID(bytes: Array(64..<80)))
        let idR = try XCTUnwrap(DeviceID(bytes: Array(80..<96)))
        let nI = Data(96..<112)
        let nR = Data(112..<128)
        let cn = Data(128..<144)
        let sn = Data(144..<160)
        let code = try PairingCode.parse("0123456789AB")
        let session = try XCTUnwrap(WireUUID.decode(TestHex.decode("00112233445546778899aabbccddeeff"), requireV4: true))
        let sdp = Data("v=0\r\ns=-\r\n".utf8)

        // Verify inputs match vectors.json
        XCTAssertEqual(TestHex.encode(PairingKeySchedule.domainLabel), v["pair"])
        XCTAssertEqual(TestHex.encode(SessionKeys.domainLabel), v["sig"])
        XCTAssertEqual(TestHex.encode(code.code12), v["code"])
        XCTAssertEqual(TestHex.encode(skI), v["skI"])
        XCTAssertEqual(TestHex.encode(skR), v["skR"])
        XCTAssertEqual(TestHex.encode(Data(idI.bytes)), v["idI"])
        XCTAssertEqual(TestHex.encode(Data(idR.bytes)), v["idR"])
        XCTAssertEqual(TestHex.encode(nI), v["nI"])
        XCTAssertEqual(TestHex.encode(nR), v["nR"])
        XCTAssertEqual(TestHex.encode(cn), v["cn"])
        XCTAssertEqual(TestHex.encode(sn), v["sn"])
        XCTAssertEqual(TestHex.encode(WireUUID.networkBytes(session)), v["session"])
        XCTAssertEqual(TestHex.encode(sdp), v["sdp"])

        // X25519 public keys
        let epkI = try WireCrypto.x25519PublicKey(rawPrivateKey: skI)
        let epkR = try WireCrypto.x25519PublicKey(rawPrivateKey: skR)
        XCTAssertEqual(TestHex.encode(epkI), v["epkI"])
        XCTAssertEqual(TestHex.encode(epkR), v["epkR"])

        // Participant payloads A ("I") and B ("R")
        let payloadA = try PairingParticipantPayload(id: idI, name: "iPad", ephemeralPublicKey: epkI, nonce: nI)
        let payloadB = try PairingParticipantPayload(id: idR, name: "Mac", ephemeralPublicKey: epkR, nonce: nR)
        XCTAssertEqual(TestHex.encode(payloadA.rawBytes), v["I"])
        XCTAssertEqual(TestHex.encode(payloadB.rawBytes), v["R"])

        // Pairing key schedule (both sides must produce identical outputs)
        let schedI = try PairingKeySchedule(
            ownPrivateKey: skI,
            peerPublicKey: epkR,
            rawA: payloadA.rawBytes,
            rawB: payloadB.rawBytes,
            code: code
        )
        let schedR = try PairingKeySchedule(
            ownPrivateKey: skR,
            peerPublicKey: epkI,
            rawA: payloadA.rawBytes,
            rawB: payloadB.rawBytes,
            code: code
        )

        XCTAssertEqual(TestHex.encode(schedI.sharedSecretZ), v["Z"])
        XCTAssertEqual(TestHex.encode(schedR.sharedSecretZ), v["Z"])
        XCTAssertEqual(TestHex.encode(schedI.transcriptHash), v["TH"])
        XCTAssertEqual(TestHex.encode(schedI.prk), v["PRK"])
        XCTAssertEqual(TestHex.encode(schedI.kcI), v["KcI"])
        XCTAssertEqual(TestHex.encode(schedI.kcR), v["KcR"])
        XCTAssertEqual(TestHex.encode(schedI.pairingKey), v["K"])
        XCTAssertEqual(TestHex.encode(schedI.tagI), v["tagI"])
        XCTAssertEqual(TestHex.encode(schedI.tagR), v["tagR"])
        XCTAssertEqual(TestHex.encode(schedI.tagKR), v["tagKR"])
        XCTAssertEqual(TestHex.encode(schedI.tagKI), v["tagKI"])

        XCTAssertEqual(schedI.pairingKey, schedR.pairingKey)
        XCTAssertEqual(schedI.tagI, schedR.tagI)
        XCTAssertEqual(schedI.tagR, schedR.tagR)
        XCTAssertEqual(schedI.tagKR, schedR.tagKR)
        XCTAssertEqual(schedI.tagKI, schedR.tagKI)

        // Full pairing frames
        let pairInitFrame = try PairInitMessage(payload: payloadA).encodeFrame()
        let pairRespFrame = try PairRespMessage(payload: payloadB).encodeFrame()
        let pairConfirmIFrame = try PairConfirmIMessage(tagI: schedI.tagI).encodeFrame()
        let pairConfirmRFrame = try PairConfirmRMessage(tagR: schedR.tagR, tagKR: schedR.tagKR).encodeFrame()
        let pairDoneFrame = try PairDoneMessage(tagKI: schedI.tagKI).encodeFrame()

        XCTAssertEqual(TestHex.encode(pairInitFrame), v["PairInit"])
        XCTAssertEqual(TestHex.encode(pairRespFrame), v["PairResp"])
        XCTAssertEqual(TestHex.encode(pairConfirmIFrame), v["PairConfirmI"])
        XCTAssertEqual(TestHex.encode(pairConfirmRFrame), v["PairConfirmR"])
        XCTAssertEqual(TestHex.encode(pairDoneFrame), v["PairDone"])

        // Session key schedule
        let sessionKeys = try SessionKeys(pairingKey: schedI.pairingKey)
        XCTAssertEqual(TestHex.encode(sessionKeys.kir), v["KIR"])
        XCTAssertEqual(TestHex.encode(sessionKeys.kri), v["KRI"])

        let offerMsg = try AuthenticatedSDPMessage(session: session, sdp: sdp)
        let body = try offerMsg.encodeBodyWithoutTag()
        XCTAssertEqual(TestHex.encode(body), v["body"])

        let tagInput = try SessionKeys.tagInput(
            directionByte: 0x49,
            frameType: .offer,
            idI: idI,
            idR: idR,
            clientNonce: cn,
            serverNonce: sn,
            prevHash: SessionKeys.zeroPrevHash,
            bodyWithoutTag: body
        )
        XCTAssertEqual(TestHex.encode(tagInput), v["tagInput"])

        let offerTag = try sessionKeys.offerTag(
            idI: idI,
            idR: idR,
            clientNonce: cn,
            serverNonce: sn,
            bodyWithoutTag: body
        )
        XCTAssertEqual(TestHex.encode(offerTag), v["offerTag"])

        let helloFrame = try HelloMessage(idI: idI, clientNonce: cn).encodeFrame()
        let challengeFrame = try ChallengeMessage(idR: idR, serverNonce: sn).encodeFrame()
        var offerBody = body
        offerBody.append(offerTag)
        let offerFrame = try FrameCodec.encode(type: .offer, body: offerBody)

        XCTAssertEqual(TestHex.encode(helloFrame), v["Hello"])
        XCTAssertEqual(TestHex.encode(challengeFrame), v["Challenge"])
        XCTAssertEqual(TestHex.encode(offerFrame), v["Offer"])
    }

    func testEndToEndStateMachinesReproduceExactVectorsJSONFrames() throws {
        let v = try loadVectorsJSON()

        let skI = Data(0..<32)
        let skR = Data(32..<64)
        let idI = try XCTUnwrap(DeviceID(bytes: Array(64..<80)))
        let idR = try XCTUnwrap(DeviceID(bytes: Array(80..<96)))
        let nI = Data(96..<112)
        let nR = Data(112..<128)
        let cn = Data(128..<144)
        let sn = Data(144..<160)
        let code = try PairingCode.parse("0123-4567-89AB")
        let endpoint = try PairingEndpoint(host: "100.64.0.1", port: 47_611)
        let session = try XCTUnwrap(WireUUID.decode(TestHex.decode("00112233445546778899aabbccddeeff"), requireV4: true))
        let sdp = Data("v=0\r\ns=-\r\n".utf8)

        let clock = ManualWallClock()
        let storeI = InMemoryPairingStore(now: clock.provider())
        let storeR = InMemoryPairingStore(now: clock.provider())

        // Run PairingInitiator and PairingResponder end-to-end with deterministic random inputs.
        var initiator = PairingInitiator(
            localID: idI,
            localName: "iPad",
            endpoint: endpoint,
            code: code,
            store: storeI,
            random: QueueRandomSource(chunks: [skI, nI])
        )
        var responder = PairingResponder(
            localID: idR,
            localName: "Mac",
            store: storeR,
            random: QueueRandomSource(chunks: [skR, nR])
        )

        _ = try responder.issueCode(nowMs: 1_000, explicitCode: code)
        let exchangeID = UUID()

        guard case let .sendFrame(pairInitBytes, _) = initiator.start(nowMs: 1_000) else {
            return XCTFail("Expected PairInit")
        }
        XCTAssertEqual(TestHex.encode(pairInitBytes), v["PairInit"])

        let respActions = responder.admitConnection(
            exchangeID: exchangeID,
            source: "100.64.0.2",
            rawFrame: pairInitBytes,
            nowMs: 1_010
        )
        guard case let .sendFrame(_, pairRespBytes, waitConfirmI) = respActions.first else {
            return XCTFail("Expected PairResp, got \(respActions)")
        }
        XCTAssertEqual(TestHex.encode(pairRespBytes), v["PairResp"])

        guard case let .sendFrame(pairConfirmIBytes, _) = initiator.receive(rawFrame: pairRespBytes, nowMs: 1_020) else {
            return XCTFail("Expected PairConfirmI")
        }
        XCTAssertEqual(TestHex.encode(pairConfirmIBytes), v["PairConfirmI"])

        let confirmRActions = responder.receiveFrame(
            exchangeID: exchangeID,
            waitToken: waitConfirmI.token,
            rawFrame: pairConfirmIBytes,
            nowMs: 1_030,
            wallNow: clock.now
        )
        guard confirmRActions.count == 2,
              case .stagedPending = confirmRActions[0],
              case let .sendFrame(_, pairConfirmRBytes, waitDone) = confirmRActions[1] else {
            return XCTFail("Expected stagedPending + PairConfirmR, got \(confirmRActions)")
        }
        XCTAssertEqual(TestHex.encode(pairConfirmRBytes), v["PairConfirmR"])

        guard case let .completed(_, pairDoneBytes) = initiator.receive(rawFrame: pairConfirmRBytes, nowMs: 1_040) else {
            return XCTFail("Expected PairDone")
        }
        XCTAssertEqual(TestHex.encode(pairDoneBytes), v["PairDone"])

        let doneActions = responder.receiveFrame(
            exchangeID: exchangeID,
            waitToken: waitDone.token,
            rawFrame: pairDoneBytes,
            nowMs: 1_050,
            wallNow: clock.now
        )
        guard case .promoted = doneActions.first else {
            return XCTFail("Expected promoted, got \(doneActions)")
        }

        // Now run SessionInitiator and SessionResponder using the paired stores!
        let peerI = try XCTUnwrap(try storeI.load().active.first)
        XCTAssertEqual(TestHex.encode(peerI.key), v["K"])

        var sInitiator = SessionInitiator(
            localID: idI,
            pinnedPeer: peerI,
            random: QueueRandomSource(chunks: [cn])
        )
        var sResponder = SessionResponder(
            localID: idR,
            store: storeR,
            random: QueueRandomSource(chunks: [sn])
        )
        _ = sResponder.begin(nowMs: 2_000)

        let startRes = try sInitiator.start(nowMs: 2_000)
        guard case let .sendHello(helloBytes, _) = startRes else {
            return XCTFail("Expected Hello")
        }
        XCTAssertEqual(TestHex.encode(helloBytes), v["Hello"])

        let helloRes = sResponder.receiveHello(rawFrame: helloBytes, nowMs: 2_010, wallNow: clock.now)
        guard case let .sendChallenge(challengeBytes, _) = helloRes else {
            return XCTFail("Expected Challenge, got \(helloRes)")
        }
        XCTAssertEqual(TestHex.encode(challengeBytes), v["Challenge"])

        XCTAssertEqual(sInitiator.receiveChallenge(rawFrame: challengeBytes, nowMs: 2_020), .readyForOffer)

        let offerBuild = sInitiator.buildOffer(session: session, sdp: sdp, nowMs: 2_030)
        guard case let .sendOffer(offerBytes, _) = offerBuild else {
            return XCTFail("Expected Offer, got \(offerBuild)")
        }
        XCTAssertEqual(TestHex.encode(offerBytes), v["Offer"])

        let offerRes = sResponder.receiveOffer(rawFrame: offerBytes, nowMs: 2_040, wallNow: clock.now)
        guard case let .admitted(admission) = offerRes else {
            return XCTFail("Expected admitted, got \(offerRes)")
        }
        XCTAssertEqual(admission.session, session)
        XCTAssertEqual(admission.sdp, sdp)
        XCTAssertFalse(admission.promotedFromPending)

        // Also test Answer and verify prev = H(Offer body including tag, excluding prefix and type).
        let answerSDP = Data("v=0\r\ns=answer\r\n".utf8)
        let commitRes = sResponder.commitAnswer(sdp: answerSDP)
        guard case let .sendAnswer(answerBytes) = commitRes else {
            return XCTFail("Expected sendAnswer, got \(commitRes)")
        }

        // Cross-check Answer tag and full frame directly against independent Python calculation.
        let offerFrameDecoded = try FrameCodec.decodeSingle(offerBytes)
        let expectedPrev = WireCrypto.sha256(offerFrameDecoded.body)
        XCTAssertEqual(
            TestHex.encode(expectedPrev),
            "ce98f1391071c1c813e0f16da51b2e1811791da803a84388f63d586f49ab909c"
        )
        XCTAssertEqual(
            TestHex.encode(answerBytes),
            "000000421300112233445546778899aabbccddeeff000f763d300d0a733d616e737765720d0ae5b8f00d121ed82405f7dcc7030530fb6724232ae85313a9f31f1036e213741e"
        )
        let answerFrameDecoded = try FrameCodec.decodeSingle(answerBytes)
        let (ansBodyNoTag, ansTag) = try AuthenticatedSDPMessage.splitTaggedBody(answerFrameDecoded.body)
        XCTAssertEqual(
            TestHex.encode(ansTag),
            "e5b8f00d121ed82405f7dcc7030530fb6724232ae85313a9f31f1036e213741e"
        )
        let keys = try SessionKeys(pairingKey: peerI.key)
        let expectedAnswerTag = try keys.replyTag(
            frameType: .answer,
            idI: idI,
            idR: idR,
            clientNonce: cn,
            serverNonce: sn,
            offerBodyHash: expectedPrev,
            bodyWithoutTag: ansBodyNoTag
        )
        XCTAssertEqual(ansTag, expectedAnswerTag)

        let replyRes = sInitiator.receiveReply(rawFrame: answerBytes, nowMs: 2_050)
        XCTAssertEqual(replyRes, .answer(session: session, sdp: answerSDP, revision: peerI.revision))

        // Cross-check signed Reject(noCandidate = 7) frame and tag against independent Python calculation.
        var sResponderRej = SessionResponder(
            localID: idR,
            store: storeR,
            random: QueueRandomSource(chunks: [sn])
        )
        _ = sResponderRej.begin(nowMs: 3_000)
        _ = sResponderRej.receiveHello(rawFrame: helloBytes, nowMs: 3_010, wallNow: clock.now)
        guard case .admitted = sResponderRej.receiveOffer(rawFrame: offerBytes, nowMs: 3_020, wallNow: clock.now) else {
            return XCTFail("Expected Offer admission for Reject vector check")
        }
        guard case let .sendReject(rejReason, rejectBytes) = sResponderRej.commitReject(reason: .noCandidate) else {
            return XCTFail("Expected sendReject")
        }
        XCTAssertEqual(rejReason, .noCandidate)
        XCTAssertEqual(
            TestHex.encode(rejectBytes),
            "000000321400112233445546778899aabbccddeeff0765a1a998b4f8f2613db351e4903e085b4e7668abb78e09cfe2b217798836e9ee"
        )
    }
}
