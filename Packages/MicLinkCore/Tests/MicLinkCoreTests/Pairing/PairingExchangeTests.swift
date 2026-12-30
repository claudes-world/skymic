// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class PairingExchangeTests: XCTestCase {
    private func makeID(_ byte: UInt8) throws -> DeviceID {
        try XCTUnwrap(DeviceID(bytes: Array(repeating: byte, count: 16)))
    }

    private func endpoint() throws -> PairingEndpoint {
        try PairingEndpoint(host: "100.64.0.1", port: 47_611)
    }

    private func runFullPairing(
        initiator: inout PairingInitiator,
        responder: inout PairingResponder,
        source: String = "100.64.0.2",
        startMs: UInt64 = 1_000,
        wallNow: Date
    ) throws -> (promotedRevision: UUID, invalidatedRevisions: [UUID], initiatorRevision: UUID) {
        let exID = UUID()
        guard case let .sendFrame(initBytes, _) = initiator.start(nowMs: startMs) else {
            throw PairingFailure.malformed
        }
        let r1 = responder.admitConnection(exchangeID: exID, source: source, rawFrame: initBytes, nowMs: startMs + 10)
        guard case let .sendFrame(_, respBytes, waitConfirmI) = r1.first else {
            throw PairingFailure.malformed
        }
        guard case let .sendFrame(confirmIBytes, _) = initiator.receive(rawFrame: respBytes, nowMs: startMs + 20) else {
            throw PairingFailure.malformed
        }
        let r2 = responder.receiveFrame(exchangeID: exID, waitToken: waitConfirmI.token, rawFrame: confirmIBytes, nowMs: startMs + 30, wallNow: wallNow)
        guard r2.count == 2, case let .sendFrame(_, confirmRBytes, waitDone) = r2[1] else {
            throw PairingFailure.malformed
        }
        guard case let .completed(initRev, doneBytes) = initiator.receive(rawFrame: confirmRBytes, nowMs: startMs + 40) else {
            throw PairingFailure.malformed
        }
        let r3 = responder.receiveFrame(exchangeID: exID, waitToken: waitDone.token, rawFrame: doneBytes, nowMs: startMs + 50, wallNow: wallNow)
        guard case let .promoted(promotedRev, invalidated) = r3.first else {
            throw PairingFailure.malformed
        }
        return (promotedRev, invalidated, initRev)
    }

    func testUnicodeDeviceNamesPreservedWithoutNormalizationAndMax64MaxPlusOne65() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x01)
        let idR = try makeID(0x02)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")

        // NFD name (6 bytes: "cafe" + U+0301) and 64-byte multibyte name (16 x 4-byte emoji = 64 UTF-8 bytes)
        let nfdName = "cafe\u{0301}"
        let emoji64Name = String(repeating: "🎙", count: 16)
        XCTAssertEqual(nfdName.utf8.count, 6)
        XCTAssertEqual(emoji64Name.utf8.count, 64)

        let storeI = InMemoryPairingStore(now: clock.provider())
        let storeR = InMemoryPairingStore(now: clock.provider())
        var initiator = PairingInitiator(localID: idI, localName: nfdName, endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 10))
        var responder = PairingResponder(localID: idR, localName: emoji64Name, store: storeR, random: SequenceRandomSource(start: 80))
        _ = try responder.issueCode(nowMs: 100, explicitCode: code)

        _ = try runFullPairing(initiator: &initiator, responder: &responder, wallNow: clock.now)

        let savedOnR = try XCTUnwrap(try storeR.load().active.first)
        let savedOnI = try XCTUnwrap(try storeI.load().active.first)
        // Exact UTF-8 bytes preserved without normalization!
        XCTAssertEqual(Data(savedOnR.name.utf8), Data(nfdName.utf8))
        XCTAssertEqual(Data(savedOnI.name.utf8), Data(emoji64Name.utf8))
        XCTAssertEqual(savedOnR.key, savedOnI.key)

        // Max + 1 = 65 UTF-8 bytes rejected on wire and initiator start
        let bad65 = emoji64Name + "x"
        XCTAssertEqual(bad65.utf8.count, 65)
        var badInit = PairingInitiator(localID: idI, localName: bad65, endpoint: ep, code: code, store: storeI)
        XCTAssertEqual(badInit.start(nowMs: 200), .failed(.malformed))

        // Invalid UTF-8 in PairInit name rejected by responder
        var badBody = ByteWriter()
        badBody.writeUInt8(0x01)
        badBody.writeDeviceID(idI)
        badBody.writeUInt16BE(2)
        badBody.writeBytes(Data([0xED, 0xA0])) // invalid UTF-8
        badBody.writeBytes(Data(repeating: 0x09, count: 32))
        badBody.writeBytes(Data(repeating: 0x01, count: 16))
        let badWire = try FrameCodec.encode(type: .pairInit, body: badBody.data)
        _ = try responder.issueCode(nowMs: 300, explicitCode: code)
        let badExID = UUID()
        let badRes = responder.admitConnection(exchangeID: badExID, source: "100.64.0.9", rawFrame: badWire, nowMs: 310)
        XCTAssertEqual(badRes.first, .closeExchange(exchangeID: badExID, failure: .malformed))
    }

    func testLowOrderX25519PublicKeyAllZeroSharedSecretRejectedOnBothSides() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x11)
        let idR = try makeID(0x22)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")

        // Low-order Curve25519 points that produce all-zero shared secret Z
        let lowOrderPoints: [Data] = [
            Data(repeating: 0x00, count: 32),
            Data([0x01] + Array(repeating: 0x00, count: 31)),
            TestHex.decode("e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800"),
        ]

        for lowPoint in lowOrderPoints {
            // Responder rejects low-order epkI
            let storeR = InMemoryPairingStore(now: clock.provider())
            var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 33))
            _ = try responder.issueCode(nowMs: 1_000, explicitCode: code)
            let badPayloadA = try PairingParticipantPayload(id: idI, name: "iPad", ephemeralPublicKey: lowPoint, nonce: Data(repeating: 1, count: 16))
            let badInitBytes = try PairInitMessage(payload: badPayloadA).encodeFrame()
            let exID = UUID()
            let actions = responder.admitConnection(exchangeID: exID, source: "100.64.0.5", rawFrame: badInitBytes, nowMs: 1_010)
            guard case let .sendRejectAndClose(id, reason, _) = actions.first else {
                return XCTFail("Expected PairReject(.failed) on low-order epkI, got \(actions)")
            }
            XCTAssertEqual(id, exID)
            XCTAssertEqual(reason, .failed)
            XCTAssertEqual(responder.failureCount(forSource: "100.64.0.5"), 1)

            // Initiator rejects low-order epkR
            let storeI = InMemoryPairingStore(now: clock.provider())
            var initiator = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 55))
            _ = initiator.start(nowMs: 1_000)
            let badPayloadB = try PairingParticipantPayload(id: idR, name: "Mac", ephemeralPublicKey: lowPoint, nonce: Data(repeating: 2, count: 16))
            let badRespBytes = try PairRespMessage(payload: badPayloadB).encodeFrame()
            XCTAssertEqual(initiator.receive(rawFrame: badRespBytes, nowMs: 1_010), .failed(.invalidKey))
        }
    }

    func testForgedTagsPairConfirmIPairConfirmRAndPairDone() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x01)
        let idR = try makeID(0x02)
        let ep = try endpoint()
        let rightCode = try PairingCode.parse("0123-4567-89AB")
        let wrongCode = try PairingCode.parse("9999-8888-7777")

        let existingActive = try XCTUnwrap(PeerRecord(id: try makeID(0x77), revision: UUID(), name: "Old", key: Data(repeating: 0xCC, count: 32), endpoint: nil))
        let existingLocal = try XCTUnwrap(PeerRecord(id: try makeID(0x88), revision: UUID(), name: "OldMac", key: Data(repeating: 0xDD, count: 32), endpoint: "100.64.0.9:47611"))

        // 1. Forged tagI (wrong code): R replies PairReject(3 failed), sends NO PairConfirmR / code-derived proof, active intact!
        let storeR = InMemoryPairingStore(active: [existingActive], now: clock.provider())
        let storeI = InMemoryPairingStore(active: [existingLocal], now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 20))
        _ = try responder.issueCode(nowMs: 1_000, explicitCode: rightCode)
        var badCodeInit = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: wrongCode, store: storeI, random: SequenceRandomSource(start: 60))

        let ex1 = UUID()
        guard case let .sendFrame(initBytes, _) = badCodeInit.start(nowMs: 1_000) else { return XCTFail() }
        let r1 = responder.admitConnection(exchangeID: ex1, source: "100.64.0.2", rawFrame: initBytes, nowMs: 1_010)
        guard case let .sendFrame(_, respBytes, wait1) = r1.first else { return XCTFail() }
        guard case let .sendFrame(badConfirmI, _) = badCodeInit.receive(rawFrame: respBytes, nowMs: 1_020) else { return XCTFail() }

        let r2 = responder.receiveFrame(exchangeID: ex1, waitToken: wait1.token, rawFrame: badConfirmI, nowMs: 1_030, wallNow: clock.now)
        XCTAssertEqual(r2.count, 1)
        guard case let .sendRejectAndClose(_, reason, rejectFrame) = r2[0] else {
            return XCTFail("Expected PairReject(.failed), got \(r2)")
        }
        XCTAssertEqual(reason, .failed)
        XCTAssertEqual(try FrameCodec.decodeSingle(rejectFrame).frameType, .pairReject)
        XCTAssertNil(try storeR.load().pending)
        XCTAssertEqual(try storeR.load().active.map(\.revision), [existingActive.revision])
        XCTAssertEqual(responder.failureCount(forSource: "100.64.0.2"), 1)

        // 2. Forged PairConfirmR: flip 1 bit in tagR, then flip 1 bit in tagKR -> I must reject BOTH and preserve existingLocal!
        for corruptSecondTag in [false, true] {
            var goodInit = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: rightCode, store: storeI, random: SequenceRandomSource(start: 100))
            _ = try responder.issueCode(nowMs: 2_000, explicitCode: rightCode)
            let ex = UUID()
            guard case let .sendFrame(ib, _) = goodInit.start(nowMs: 2_000) else { return XCTFail() }
            guard case let .sendFrame(_, rb, waitC) = responder.admitConnection(exchangeID: ex, source: "100.64.0.2", rawFrame: ib, nowMs: 2_010).first else { return XCTFail() }
            guard case let .sendFrame(ci, _) = goodInit.receive(rawFrame: rb, nowMs: 2_020) else { return XCTFail() }
            let crActions = responder.receiveFrame(exchangeID: ex, waitToken: waitC.token, rawFrame: ci, nowMs: 2_030, wallNow: clock.now)
            guard crActions.count == 2, case let .sendFrame(_, crBytes, _) = crActions[1] else { return XCTFail() }

            var forged = crBytes
            // Header (4) + type (1) + tagR (32) + tagKR (32)
            let bitIndex = corruptSecondTag ? (5 + 32) : 5
            forged[bitIndex] ^= 0x01
            XCTAssertEqual(goodInit.receive(rawFrame: forged, nowMs: 2_040), .failed(.badTag))
            XCTAssertEqual(try storeI.load().active.map(\.revision), [existingLocal.revision])
        }

        // 3. Forged PairDone (bad tagKI): R rejects, leaves active intact and does NOT promote pending!
        var goodInit2 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: rightCode, store: storeI, random: SequenceRandomSource(start: 140))
        _ = try responder.issueCode(nowMs: 3_000, explicitCode: rightCode)
        let ex3 = UUID()
        guard case let .sendFrame(ib3, _) = goodInit2.start(nowMs: 3_000) else { return XCTFail() }
        guard case let .sendFrame(_, rb3, waitC3) = responder.admitConnection(exchangeID: ex3, source: "100.64.0.2", rawFrame: ib3, nowMs: 3_010).first else { return XCTFail() }
        guard case let .sendFrame(ci3, _) = goodInit2.receive(rawFrame: rb3, nowMs: 3_020) else { return XCTFail() }
        let cr3 = responder.receiveFrame(exchangeID: ex3, waitToken: waitC3.token, rawFrame: ci3, nowMs: 3_030, wallNow: clock.now)
        guard case let .stagedPending(_, pendingRev, _) = cr3[0],
              case let .sendFrame(_, cr3Bytes, waitD3) = cr3[1] else { return XCTFail() }
        guard case let .completed(_, doneBytes) = goodInit2.receive(rawFrame: cr3Bytes, nowMs: 3_040) else { return XCTFail() }

        var forgedDone = doneBytes
        forgedDone[5] ^= 0x80
        let doneRes = responder.receiveFrame(exchangeID: ex3, waitToken: waitD3.token, rawFrame: forgedDone, nowMs: 3_050, wallNow: clock.now)
        XCTAssertEqual(doneRes, [.closeExchange(exchangeID: ex3, failure: .badTag)])
        XCTAssertEqual(try storeR.load().active.map(\.revision), [existingActive.revision])
        XCTAssertEqual(try storeR.load().pending?.revision, pendingRev)
    }

    func testBusyLeavesCodeUntouchedCodeExpiryCancelRegenAndAttemptLimits5PerSource20Total() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x01)
        let idR = try makeID(0x02)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")
        let wrongCode = try PairingCode.parse("ZZZZ-ZZZZ-ZZZZ")

        let storeR = InMemoryPairingStore(now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 1))

        // 1. Busy leaves code untouched
        let (issued1, _) = try responder.issueCode(nowMs: 1_000, explicitCode: code)
        var initA = PairingInitiator(localID: idI, localName: "iPadA", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 10))
        var initB = PairingInitiator(localID: idI, localName: "iPadB", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 50))
        let exA = UUID(), exB = UUID()
        guard case let .sendFrame(initABytes, _) = initA.start(nowMs: 1_000),
              case let .sendFrame(initBBytes, _) = initB.start(nowMs: 1_000) else { return XCTFail() }
        _ = responder.admitConnection(exchangeID: exA, source: "100.64.0.10", rawFrame: initABytes, nowMs: 1_010)

        let busyActions = responder.admitConnection(exchangeID: exB, source: "100.64.0.11", rawFrame: initBBytes, nowMs: 1_020)
        guard case let .sendRejectAndClose(bID, reason, _) = busyActions.first else { return XCTFail() }
        XCTAssertEqual(bID, exB)
        XCTAssertEqual(reason, .busy)
        // Malformed frame while busy closes without sending PairReject(.busy) and leaves active exchange untouched
        let exBadBusy = UUID()
        XCTAssertEqual(
            responder.admitConnection(exchangeID: exBadBusy, source: "100.64.0.12", rawFrame: Data([0x00, 0x00, 0x00, 0x01, 0x01]), nowMs: 1_025),
            [.closeExchange(exchangeID: exBadBusy, failure: .malformed)]
        )
        // Code untouched and zero failures recorded from busy!
        XCTAssertEqual(responder.activeCodeInfo?.token, issued1.token)
        XCTAssertEqual(responder.currentTotalFailures, 0)
        XCTAssertEqual(responder.activeExchangeID, exA)

        // 2. Code regeneration invalidates prior code and closes unfinished exchange A
        let (issued2, regenActions) = try responder.issueCode(nowMs: 2_000, explicitCode: code)
        XCTAssertNotEqual(issued2.token, issued1.token)
        XCTAssertEqual(regenActions, [.closeExchange(exchangeID: exA, failure: .cancelled)])
        // Late expiry callback for stale codeToken 1 is ignored
        XCTAssertTrue(responder.handleCodeExpiry(codeToken: issued1.token, nowMs: 700_000).isEmpty)
        XCTAssertTrue(responder.hasActiveCode)

        // 3. Code expires at exact 10 min (600_000 ms) and closes unfinished exchange
        let exExp = UUID()
        var initExp = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 70))
        guard case let .sendFrame(expBytes, _) = initExp.start(nowMs: 2_000) else { return XCTFail() }
        _ = responder.admitConnection(exchangeID: exExp, source: "100.64.0.10", rawFrame: expBytes, nowMs: 2_000 + Timing.pairingCodeLifetimeMs - 1)
        XCTAssertEqual(responder.activeExchangeID, exExp)

        let expActions = responder.tick(nowMs: 2_000 + Timing.pairingCodeLifetimeMs)
        XCTAssertEqual(expActions, [
            .codeExpired(codeToken: issued2.token),
            .closeExchange(exchangeID: exExp, failure: .expired),
        ])
        XCTAssertFalse(responder.hasActiveCode)
        XCTAssertNil(responder.activeExchangeID)

        // Subsequent valid PairInit gets PairReject(2 expiredOrNoCode) without taking exchange slot
        let exNoCode = UUID()
        let noCodeActions = responder.admitConnection(exchangeID: exNoCode, source: "100.64.0.10", rawFrame: expBytes, nowMs: 700_000)
        guard case let .sendRejectAndClose(_, noCodeReason, _) = noCodeActions.first else { return XCTFail() }
        XCTAssertEqual(noCodeReason, .expiredOrNoCode)
        XCTAssertNil(responder.activeExchangeID)
        // Malformed frame with no code closes without sending PairReject(.expiredOrNoCode)
        let exBadNoCode = UUID()
        XCTAssertEqual(
            responder.admitConnection(exchangeID: exBadNoCode, source: "100.64.0.10", rawFrame: Data([0x00, 0x00, 0x00, 0x01, 0x01]), nowMs: 700_001),
            [.closeExchange(exchangeID: exBadNoCode, failure: .malformed)]
        )
        XCTAssertNil(responder.activeExchangeID)

        // 4. Failed attempts per code: mix of bad tagI, malformed PairInit, aborted exchange, timed-out PairConfirmI, and malformed PairConfirmI
        //    Ignore each source after 5; void code after 20 total (4 sources x 5 failures = 20)!
        let (issued3, _) = try responder.issueCode(nowMs: 800_000, explicitCode: code)
        var nowMs: UInt64 = 800_010

        for srcIdx in 1...4 {
            let src = "100.64.1.\(srcIdx)"
            // Fail #1: wrong tagI
            var badI = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: wrongCode, store: storeI, random: SequenceRandomSource(start: UInt8(srcIdx * 10)))
            let e1 = UUID()
            guard case let .sendFrame(ib, _) = badI.start(nowMs: nowMs),
                  case let .sendFrame(_, rb, wait1) = responder.admitConnection(exchangeID: e1, source: src, rawFrame: ib, nowMs: nowMs + 1).first,
                  case let .sendFrame(ci, _) = badI.receive(rawFrame: rb, nowMs: nowMs + 2) else { return XCTFail() }
            _ = responder.receiveFrame(exchangeID: e1, waitToken: wait1.token, rawFrame: ci, nowMs: nowMs + 3, wallNow: clock.now)
            nowMs += 10

            // Fail #2: malformed PairInit
            _ = responder.admitConnection(exchangeID: UUID(), source: src, rawFrame: Data([0x00, 0x00, 0x00, 0x01, 0x01]), nowMs: nowMs)
            nowMs += 10

            // Fail #3: client hangs up after PairResp before PairConfirmI (abort counts 1 failure)
            let e3 = UUID()
            var hangupI = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: UInt8(srcIdx * 10 + 3)))
            guard case let .sendFrame(ib3, _) = hangupI.start(nowMs: nowMs),
                  case let .sendFrame(_, _, wait3) = responder.admitConnection(exchangeID: e3, source: src, rawFrame: ib3, nowMs: nowMs + 1).first else { return XCTFail() }
            // Stale token ignored
            XCTAssertTrue(responder.abort(exchangeID: e3, waitToken: wait3.token + 999, nowMs: nowMs + 2).isEmpty)
            let abort3 = responder.abort(exchangeID: e3, waitToken: wait3.token, nowMs: nowMs + 2)
            XCTAssertEqual(abort3, [.closeExchange(exchangeID: e3, failure: .cancelled)])
            nowMs += 10

            // Fail #4: timeout waiting for PairConfirmI
            let e4 = UUID()
            var slowI = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: UInt8(srcIdx * 10 + 5)))
            guard case let .sendFrame(ib4, _) = slowI.start(nowMs: nowMs),
                  case let .sendFrame(_, _, wait4) = responder.admitConnection(exchangeID: e4, source: src, rawFrame: ib4, nowMs: nowMs + 1).first else { return XCTFail() }
            // Stale token ignored
            XCTAssertTrue(responder.handleWaitTimeout(exchangeID: e4, waitToken: wait4.token + 999, nowMs: wait4.deadlineMs).isEmpty)
            let to4 = responder.handleWaitTimeout(exchangeID: e4, waitToken: wait4.token, nowMs: wait4.deadlineMs)
            XCTAssertEqual(to4, [.closeExchange(exchangeID: e4, failure: .timeout)])
            nowMs = wait4.deadlineMs + 10

            // Fail #5: malformed PairConfirmI (hits per-source limit = 5; on srcIdx==4 hits total limit = 20!)
            let e5 = UUID()
            var mI = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: UInt8(srcIdx * 10 + 7)))
            guard case let .sendFrame(ib5, _) = mI.start(nowMs: nowMs),
                  case let .sendFrame(_, _, wait5) = responder.admitConnection(exchangeID: e5, source: src, rawFrame: ib5, nowMs: nowMs + 1).first else { return XCTFail() }
            let badConfirm = try FrameCodec.encode(type: .pairConfirmI, body: Data([1, 2, 3]))
            let r5 = responder.receiveFrame(exchangeID: e5, waitToken: wait5.token, rawFrame: badConfirm, nowMs: nowMs + 2, wallNow: clock.now)
            nowMs += 10

            if srcIdx < 4 {
                XCTAssertTrue(responder.isSourceIgnored(src))
                // 6th attempt from same source is IGNORED without disturbing code or total count!
                let prevTotal = responder.currentTotalFailures
                let ignoredID = UUID()
                let ig = responder.admitConnection(exchangeID: ignoredID, source: src, rawFrame: ib5, nowMs: nowMs)
                XCTAssertEqual(ig, [.ignoreSource(exchangeID: ignoredID)])
                XCTAssertEqual(responder.currentTotalFailures, prevTotal)
                XCTAssertTrue(responder.hasActiveCode)
            } else {
                // 20th total failure voids the code immediately!
                XCTAssertTrue(r5.contains(.codeVoided(codeToken: issued3.token)))
                XCTAssertFalse(responder.hasActiveCode)
            }
        }
    }

    func testFailedWritesOnStageReplaceLocalAndPromotePreserveStateAndCode() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x01)
        let idR = try makeID(0x02)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")

        let priorActiveR = try XCTUnwrap(PeerRecord(id: try makeID(0xAA), revision: UUID(), name: "PriorPad", key: Data(repeating: 0x11, count: 32), endpoint: nil))
        let priorLocalI = try XCTUnwrap(PeerRecord(id: try makeID(0xBB), revision: UUID(), name: "PriorMac", key: Data(repeating: 0x22, count: 32), endpoint: "100.64.0.9:47611"))

        let storeR = InMemoryPairingStore(active: [priorActiveR], now: clock.provider())
        let storeI = InMemoryPairingStore(active: [priorLocalI], now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 20))
        let (codeInfo, _) = try responder.issueCode(nowMs: 1_000, explicitCode: code)

        // 1. R storage failure on stage() returns PairReject(4 storage), preserves code & records!
        storeR.failNextWrite(.storageFailure("keychain write error"))
        var init1 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 40))
        let ex1 = UUID()
        guard case let .sendFrame(ib1, _) = init1.start(nowMs: 1_000),
              case let .sendFrame(_, rb1, wait1) = responder.admitConnection(exchangeID: ex1, source: "100.64.0.2", rawFrame: ib1, nowMs: 1_010).first,
              case let .sendFrame(ci1, _) = init1.receive(rawFrame: rb1, nowMs: 1_020) else { return XCTFail() }
        let stageFail = responder.receiveFrame(exchangeID: ex1, waitToken: wait1.token, rawFrame: ci1, nowMs: 1_030, wallNow: clock.now)
        guard case let .sendRejectAndClose(_, reason, rejectBytes) = stageFail.first else { return XCTFail() }
        XCTAssertEqual(reason, .storage)
        // Code preserved (same token, still active, 0 failures!) and store untouched!
        XCTAssertEqual(responder.activeCodeInfo?.token, codeInfo.token)
        XCTAssertEqual(responder.currentTotalFailures, 0)
        XCTAssertEqual(try storeR.load().active.map(\.revision), [priorActiveR.revision])
        XCTAssertNil(try storeR.load().pending)
        // Initiator receives PairReject(.storage)
        XCTAssertEqual(init1.receive(rawFrame: rejectBytes, nowMs: 1_040), .failed(.rejected(.storage)))

        // 2. Retry with the SAME preserved code: R stages pending & consumes code; I fails replaceLocal -> preserves priorLocalI & sends NO PairDone!
        storeI.failNextWrite(.storageFailure("iOS keychain write error"))
        var init2 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 80))
        let ex2 = UUID()
        guard case let .sendFrame(ib2, _) = init2.start(nowMs: 2_000),
              case let .sendFrame(_, rb2, wait2) = responder.admitConnection(exchangeID: ex2, source: "100.64.0.2", rawFrame: ib2, nowMs: 2_010).first,
              case let .sendFrame(ci2, _) = init2.receive(rawFrame: rb2, nowMs: 2_020) else { return XCTFail() }
        let stageOk = responder.receiveFrame(exchangeID: ex2, waitToken: wait2.token, rawFrame: ci2, nowMs: 2_030, wallNow: clock.now)
        guard stageOk.count == 2, case let .sendFrame(_, cr2, _) = stageOk[1] else { return XCTFail() }
        XCTAssertFalse(responder.hasActiveCode) // consumed!

        XCTAssertEqual(init2.receive(rawFrame: cr2, nowMs: 2_040), .failed(.storageFailed))
        XCTAssertEqual(try storeI.load().active.map(\.revision), [priorLocalI.revision])

        // 3. Failed write on R promote() during PairDone leaves BOTH active and pending intact!
        _ = try responder.issueCode(nowMs: 3_000, explicitCode: code)
        var init3 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 120))
        let ex3 = UUID()
        guard case let .sendFrame(ib3, _) = init3.start(nowMs: 3_000),
              case let .sendFrame(_, rb3, wait3) = responder.admitConnection(exchangeID: ex3, source: "100.64.0.2", rawFrame: ib3, nowMs: 3_010).first,
              case let .sendFrame(ci3, _) = init3.receive(rawFrame: rb3, nowMs: 3_020) else { return XCTFail() }
        let stage3 = responder.receiveFrame(exchangeID: ex3, waitToken: wait3.token, rawFrame: ci3, nowMs: 3_030, wallNow: clock.now)
        guard case let .stagedPending(_, pendingRev3, _) = stage3[0],
              case let .sendFrame(_, cr3, waitDone3) = stage3[1],
              case let .completed(_, done3) = init3.receive(rawFrame: cr3, nowMs: 3_040) else { return XCTFail() }

        storeR.failNextWrite(.storageFailure("promote write failed"))
        let promoteFail = responder.receiveFrame(exchangeID: ex3, waitToken: waitDone3.token, rawFrame: done3, nowMs: 3_050, wallNow: clock.now)
        XCTAssertEqual(promoteFail, [.closeExchange(exchangeID: ex3, failure: .storageFailed)])
        // Both prior active AND pendingRev3 remain intact!
        let snap = try storeR.load()
        XCTAssertEqual(snap.active.map(\.revision), [priorActiveR.revision])
        XCTAssertEqual(snap.pending?.revision, pendingRev3)
    }

    func testLostConfirmRAndSameIDReplacementAndExplicitForget() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x55)
        let idR = try makeID(0x66)
        let ep = try endpoint()
        let code1 = try PairingCode.parse("0123-4567-89AB")
        let code2 = try PairingCode.parse("CDEF-GHJK-MNPQ")

        let storeR = InMemoryPairingStore(now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 10))

        // First pairing succeeds -> rev1 active
        _ = try responder.issueCode(nowMs: 1_000, explicitCode: code1)
        var init1 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code1, store: storeI, random: SequenceRandomSource(start: 50))
        let res1 = try runFullPairing(initiator: &init1, responder: &responder, startMs: 1_000, wallNow: clock.now)
        let rev1 = res1.promotedRevision

        // Lost PairConfirmR during same-ID re-pairing: active rev1 stays intact, pending expires after 10 min!
        _ = try responder.issueCode(nowMs: 2_000, explicitCode: code2)
        var initLost = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code2, store: storeI, random: SequenceRandomSource(start: 90))
        let exLost = UUID()
        guard case let .sendFrame(ibL, _) = initLost.start(nowMs: 2_000),
              case let .sendFrame(_, rbL, waitL) = responder.admitConnection(exchangeID: exLost, source: "100.64.0.2", rawFrame: ibL, nowMs: 2_010).first,
              case let .sendFrame(ciL, waitI) = initLost.receive(rawFrame: rbL, nowMs: 2_020) else { return XCTFail() }
        let stageL = responder.receiveFrame(exchangeID: exLost, waitToken: waitL.token, rawFrame: ciL, nowMs: 2_030, wallNow: clock.now)
        guard case let .stagedPending(_, lostPendingRev, _) = stageL[0],
              case let .sendFrame(_, _, waitR) = stageL[1] else { return XCTFail() }

        // PairConfirmR is dropped on the wire -> both sides time out after 5 s
        XCTAssertTrue(initLost.handleWaitTimeout(token: waitI.token, nowMs: waitI.deadlineMs))
        let rTimeout = responder.handleWaitTimeout(exchangeID: exLost, waitToken: waitR.token, nowMs: waitR.deadlineMs)
        XCTAssertEqual(rTimeout, [.closeExchange(exchangeID: exLost, failure: .timeout)])

        // Active rev1 intact on R, pending staged, I still has rev1's key!
        XCTAssertEqual(try storeR.load().active.map(\.revision), [rev1])
        XCTAssertEqual(try storeR.load().pending?.revision, lostPendingRev)
        XCTAssertEqual(try storeI.load().active.map(\.revision), [res1.initiatorRevision])

        // Pending expires alone 10 min later without touching active rev1
        clock.advance(seconds: 600)
        XCTAssertEqual(try storeR.load().active.map(\.revision), [rev1])
        XCTAssertNil(try storeR.load().pending)

        // Same-ID replacement completing via PairDone invalidates former active rev1 immediately!
        _ = try responder.issueCode(nowMs: 700_000, explicitCode: code2)
        var init2 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code2, store: storeI, random: SequenceRandomSource(start: 130))
        let res2 = try runFullPairing(initiator: &init2, responder: &responder, startMs: 700_000, wallNow: clock.now)
        let rev2 = res2.promotedRevision
        XCTAssertNotEqual(rev2, rev1)
        XCTAssertEqual(res2.invalidatedRevisions, [rev1])
        XCTAssertEqual(try storeR.load().active.map(\.revision), [rev2])

        // Explicit forget: stage a pending rev3 and open a code, then forget stale rev1 -> NO-OP!
        let pendingRec3 = try XCTUnwrap(PeerRecord(id: idI, revision: UUID(), name: "iPad", key: Data(repeating: 0xEF, count: 32), endpoint: nil))
        try storeR.stage(pendingRec3, expires: clock.now.addingTimeInterval(600))
        let (codeInfo, _) = try responder.issueCode(nowMs: 800_000, explicitCode: code1)

        XCTAssertEqual(try responder.forget(revision: rev1), .notMatched(activeRevision: rev2))
        XCTAssertEqual(try storeR.load().active.map(\.revision), [rev2])
        XCTAssertEqual(try storeR.load().pending?.revision, pendingRec3.revision)
        XCTAssertTrue(responder.hasActiveCode)

        // Explicit forget on pending revision removes pending alone, preserves active rev2, and returns activeRevision == rev2!
        let pendingForget = try responder.forget(revision: pendingRec3.revision)
        XCTAssertEqual(
            pendingForget,
            .removed(
                revision: pendingRec3.revision,
                activeRevision: rev2,
                cancelledExchangeID: nil,
                cancelledCodeToken: codeInfo.token
            )
        )
        XCTAssertEqual(try storeR.load().active.map(\.revision), [rev2])
        XCTAssertNil(try storeR.load().pending)
        XCTAssertFalse(responder.hasActiveCode)

        // Re-stage pendingRec3 and re-issue a code; explicit forget on active rev2 removes BOTH in one transaction
        // and reports activeRevision: nil!
        try storeR.stage(pendingRec3, expires: clock.now.addingTimeInterval(600))
        let (codeInfo2, _) = try responder.issueCode(nowMs: 810_000, explicitCode: code1)
        let forgetOutcome = try responder.forget(revision: rev2)
        XCTAssertEqual(
            forgetOutcome,
            .removed(
                revision: rev2,
                activeRevision: nil,
                cancelledExchangeID: nil,
                cancelledCodeToken: codeInfo2.token
            )
        )
        XCTAssertTrue(try storeR.load().active.isEmpty)
        XCTAssertNil(try storeR.load().pending)
        XCTAssertFalse(responder.hasActiveCode)
        XCTAssertEqual(try responder.forget(revision: rev2), .notMatched(activeRevision: nil))
    }

    func testCancelCodeUnsupportedVersionTrailingBytesAndWrongOrderFrames() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0x91)
        let idR = try makeID(0x92)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")

        let storeR = InMemoryPairingStore(now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 10))
        _ = try responder.issueCode(nowMs: 1_000, explicitCode: code)

        // Cancel code closes an active unfinished exchange
        var initCancel = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 20))
        let exCancel = UUID()
        guard case let .sendFrame(ibC, _) = initCancel.start(nowMs: 1_000) else { return XCTFail() }
        _ = responder.admitConnection(exchangeID: exCancel, source: "100.64.0.2", rawFrame: ibC, nowMs: 1_010)
        XCTAssertEqual(responder.cancelCode(), [.closeExchange(exchangeID: exCancel, failure: .cancelled)])
        XCTAssertFalse(responder.hasActiveCode)
        XCTAssertNil(responder.activeExchangeID)

        // Unsupported PairInit version (0x02) and trailing body bytes rejected and counted as failure
        _ = try responder.issueCode(nowMs: 2_000, explicitCode: code)
        let payloadA = try PairingParticipantPayload(
            id: idI,
            name: "iPad",
            ephemeralPublicKey: try WireCrypto.x25519PublicKey(rawPrivateKey: Data(0..<32)),
            nonce: Data(repeating: 1, count: 16)
        )
        var badVerBody = Data([0x02])
        badVerBody.append(payloadA.rawBytes)
        let badVerFrame = try FrameCodec.encode(type: .pairInit, body: badVerBody)
        let exBadVer = UUID()
        XCTAssertEqual(
            responder.admitConnection(exchangeID: exBadVer, source: "100.64.0.3", rawFrame: badVerFrame, nowMs: 2_010),
            [.closeExchange(exchangeID: exBadVer, failure: .malformed)]
        )
        XCTAssertEqual(responder.failureCount(forSource: "100.64.0.3"), 1)

        var trailingInitBody = PairInitMessage(payload: payloadA).encodeBody()
        trailingInitBody.append(0x00)
        let trailingInitFrame = try FrameCodec.encode(type: .pairInit, body: trailingInitBody)
        let exTrail = UUID()
        XCTAssertEqual(
            responder.admitConnection(exchangeID: exTrail, source: "100.64.0.3", rawFrame: trailingInitFrame, nowMs: 2_020),
            [.closeExchange(exchangeID: exTrail, failure: .malformed)]
        )
        XCTAssertEqual(responder.failureCount(forSource: "100.64.0.3"), 2)

        // Wrong-direction frame to Initiator (sending PairInit back instead of PairResp) rejected
        var initWrong = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 30))
        guard case let .sendFrame(initBytes, _) = initWrong.start(nowMs: 3_000) else { return XCTFail() }
        XCTAssertEqual(initWrong.receive(rawFrame: initBytes, nowMs: 3_010), .failed(.malformed))
    }

    func testPairDoneFailedStoreReadDoesNotPromotePending() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0xA1)
        let idR = try makeID(0xA2)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")

        let priorActive = try XCTUnwrap(
            PeerRecord(id: try makeID(0xAA), revision: UUID(), name: "PriorPad", key: Data(repeating: 0x11, count: 32), endpoint: nil)
        )
        let storeR = InMemoryPairingStore(active: [priorActive], now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 20))
        _ = try responder.issueCode(nowMs: 1_000, explicitCode: code)

        var initiator = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 60))
        let ex = UUID()
        guard case let .sendFrame(ib, _) = initiator.start(nowMs: 1_000),
              case let .sendFrame(_, rb, waitC) = responder.admitConnection(exchangeID: ex, source: "100.64.0.2", rawFrame: ib, nowMs: 1_010).first,
              case let .sendFrame(ci, _) = initiator.receive(rawFrame: rb, nowMs: 1_020) else { return XCTFail() }
        let stageActions = responder.receiveFrame(exchangeID: ex, waitToken: waitC.token, rawFrame: ci, nowMs: 1_030, wallNow: clock.now)
        guard case let .stagedPending(_, pendingRev, _) = stageActions[0],
              case let .sendFrame(_, cr, waitD) = stageActions[1],
              case let .completed(_, doneBytes) = initiator.receive(rawFrame: cr, nowMs: 1_040) else { return XCTFail() }

        // Inject a read failure on store.load() while store.promote() would otherwise succeed.
        storeR.setLoadFailure(.storageFailure("keychain read error"))
        let doneRes = responder.receiveFrame(exchangeID: ex, waitToken: waitD.token, rawFrame: doneBytes, nowMs: 1_050, wallNow: clock.now)
        storeR.setLoadFailure(nil)

        XCTAssertEqual(doneRes, [.closeExchange(exchangeID: ex, failure: .storageFailed)])
        // Promotion must NOT have occurred, leaving priorActive and pendingRev intact.
        let snap = try storeR.load()
        XCTAssertEqual(snap.active.map(\.revision), [priorActive.revision])
        XCTAssertEqual(snap.pending?.revision, pendingRev)
    }

    func testStaleReceiveFrameAfterRegenerationDoesNotConsumeBudgetOrOccupySlot() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0xB1)
        let idR = try makeID(0xB2)
        let ep = try endpoint()
        let code1 = try PairingCode.parse("0123-4567-89AB")
        let code2 = try PairingCode.parse("CDEF-GHJK-MNPQ")

        let storeR = InMemoryPairingStore(now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 10))
        _ = try responder.issueCode(nowMs: 1_000, explicitCode: code1)

        // Start exchange 1 under code 1.
        var init1 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code1, store: storeI, random: SequenceRandomSource(start: 30))
        let ex1 = UUID()
        guard case let .sendFrame(init1Bytes, _) = init1.start(nowMs: 1_000),
              case let .sendFrame(_, resp1Bytes, wait1) = responder.admitConnection(exchangeID: ex1, source: "100.64.0.2", rawFrame: init1Bytes, nowMs: 1_010).first,
              case let .sendFrame(confirmI1Bytes, _) = init1.receive(rawFrame: resp1Bytes, nowMs: 1_020) else {
            return XCTFail()
        }

        // Regenerate code -> closes ex1 and issues code 2 with zero failures and free exchange slot.
        let (issued2, regenActions) = try responder.issueCode(nowMs: 1_050, explicitCode: code2)
        XCTAssertEqual(regenActions, [.closeExchange(exchangeID: ex1, failure: .cancelled)])
        XCTAssertNil(responder.activeExchangeID)

        // 1. Delayed PairConfirmI from closed ex1 returns no action and does NOT charge code 2.
        XCTAssertEqual(
            responder.receiveFrame(exchangeID: ex1, waitToken: wait1.token, rawFrame: confirmI1Bytes, nowMs: 1_060, wallNow: clock.now),
            []
        )
        XCTAssertEqual(responder.currentTotalFailures, 0)
        XCTAssertEqual(responder.failureCount(forSource: "100.64.0.2"), 0)
        XCTAssertNil(responder.activeExchangeID)
        XCTAssertEqual(responder.activeCodeInfo?.token, issued2.token)

        // 2. Delayed valid PairInit delivered via receiveFrame returns no action and does NOT occupy the new exchange slot.
        XCTAssertEqual(
            responder.receiveFrame(exchangeID: ex1, waitToken: wait1.token, rawFrame: init1Bytes, nowMs: 1_065, wallNow: clock.now),
            []
        )
        XCTAssertEqual(responder.currentTotalFailures, 0)
        XCTAssertNil(responder.activeExchangeID)

        // 3. Delayed malformed raw bytes delivered via receiveFrame also return no action and change no counter.
        XCTAssertEqual(
            responder.receiveFrame(exchangeID: ex1, waitToken: wait1.token, rawFrame: Data([0x00, 0x00, 0x00, 0x00]), nowMs: 1_070, wallNow: clock.now),
            []
        )
        XCTAssertEqual(responder.currentTotalFailures, 0)

        // 4. Admit a new exchange ex2 under code 2; stale callbacks for ex1 or wrong waitToken for ex2 do nothing.
        var init2 = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code2, store: storeI, random: SequenceRandomSource(start: 70))
        let ex2 = UUID()
        guard case let .sendFrame(init2Bytes, _) = init2.start(nowMs: 1_100),
              case let .sendFrame(_, resp2Bytes, wait2) = responder.admitConnection(exchangeID: ex2, source: "100.64.0.2", rawFrame: init2Bytes, nowMs: 1_110).first,
              case let .sendFrame(confirmI2Bytes, _) = init2.receive(rawFrame: resp2Bytes, nowMs: 1_120) else {
            return XCTFail()
        }
        // Wrong exchangeID while ex2 active
        XCTAssertEqual(
            responder.receiveFrame(exchangeID: ex1, waitToken: wait2.token, rawFrame: confirmI1Bytes, nowMs: 1_125, wallNow: clock.now),
            []
        )
        // Wrong waitToken for active ex2
        XCTAssertEqual(
            responder.receiveFrame(exchangeID: ex2, waitToken: wait1.token, rawFrame: confirmI1Bytes, nowMs: 1_126, wallNow: clock.now),
            []
        )
        XCTAssertEqual(responder.activeExchangeID, ex2)
        XCTAssertEqual(responder.currentTotalFailures, 0)

        // Valid PairConfirmI with exact (ex2, wait2.token) succeeds cleanly!
        let stage2 = responder.receiveFrame(exchangeID: ex2, waitToken: wait2.token, rawFrame: confirmI2Bytes, nowMs: 1_130, wallNow: clock.now)
        guard stage2.count == 2,
              case .stagedPending = stage2[0],
              case let .sendFrame(_, cr2Bytes, waitDone2) = stage2[1],
              case let .completed(_, done2Bytes) = init2.receive(rawFrame: cr2Bytes, nowMs: 1_140) else {
            return XCTFail("Expected ex2 to stage pending")
        }
        // Stale wait2.token delivered while awaiting PairDone does nothing and leaves ex2 intact.
        XCTAssertEqual(
            responder.receiveFrame(exchangeID: ex2, waitToken: wait2.token, rawFrame: done2Bytes, nowMs: 1_145, wallNow: clock.now),
            []
        )
        XCTAssertEqual(responder.activeExchangeID, ex2)

        // Exact (ex2, waitDone2.token) promotes cleanly.
        let promoted = responder.receiveFrame(exchangeID: ex2, waitToken: waitDone2.token, rawFrame: done2Bytes, nowMs: 1_150, wallNow: clock.now)
        guard case .promoted = promoted.first else {
            return XCTFail("Expected promotion, got \(promoted)")
        }
    }

    func testAbortBeforeCodeConsumptionCountsFailureAndAfterPairConfirmRKeepsPending() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0xC1)
        let idR = try makeID(0xC2)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")

        let storeR = InMemoryPairingStore(now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 10))
        let (codeInfo, _) = try responder.issueCode(nowMs: 1_000, explicitCode: code)

        // Stale abort with no active exchange returns no action and changes nothing.
        XCTAssertEqual(responder.abort(exchangeID: UUID(), waitToken: 1, nowMs: 1_005), [])
        XCTAssertEqual(responder.currentTotalFailures, 0)
        XCTAssertTrue(responder.hasActiveCode)

        // 1. Before code consumption: hanging up 5 times from one source counts 5 failures and ignores that source,
        //    while keeping the active code intact.
        let attacker = "100.64.9.9"
        var nowMs: UInt64 = 1_010
        for attempt in 1...Timing.maxPairingFailuresPerSource {
            var initAtt = PairingInitiator(localID: idI, localName: "Attacker", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: UInt8(attempt * 15)))
            let ex = UUID()
            guard case let .sendFrame(ib, _) = initAtt.start(nowMs: nowMs),
                  case let .sendFrame(_, _, wait) = responder.admitConnection(exchangeID: ex, source: attacker, rawFrame: ib, nowMs: nowMs + 1).first else {
                return XCTFail("Expected admission on attempt \(attempt)")
            }
            // Stale exchangeID or waitToken produces no action and leaves exchange open.
            XCTAssertEqual(responder.abort(exchangeID: UUID(), waitToken: wait.token, nowMs: nowMs + 2), [])
            XCTAssertEqual(responder.abort(exchangeID: ex, waitToken: wait.token + 1, nowMs: nowMs + 2), [])
            XCTAssertEqual(responder.activeExchangeID, ex)
            XCTAssertEqual(responder.failureCount(forSource: attacker), attempt - 1)

            // Real abort releases exchange, keeps code, and counts 1 failure.
            let abortActions = responder.abort(exchangeID: ex, waitToken: wait.token, nowMs: nowMs + 3)
            XCTAssertEqual(abortActions, [.closeExchange(exchangeID: ex, failure: .cancelled)])
            XCTAssertNil(responder.activeExchangeID)
            XCTAssertEqual(responder.activeCodeInfo?.token, codeInfo.token)
            XCTAssertEqual(responder.failureCount(forSource: attacker), attempt)
            XCTAssertEqual(responder.currentTotalFailures, attempt)
            nowMs += 10
        }

        // 6th attempt from attacker is ignored!
        XCTAssertTrue(responder.isSourceIgnored(attacker))
        var blockedInit = PairingInitiator(localID: idI, localName: "Attacker", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 200))
        let blockedEx = UUID()
        guard case let .sendFrame(blockedBytes, _) = blockedInit.start(nowMs: nowMs) else { return XCTFail() }
        XCTAssertEqual(
            responder.admitConnection(exchangeID: blockedEx, source: attacker, rawFrame: blockedBytes, nowMs: nowMs + 1),
            [.ignoreSource(exchangeID: blockedEx)]
        )

        // 2. After PairConfirmR: abort releases exchange, keeps staged pending record, counts nothing.
        let honest = "100.64.2.2"
        var honestInit = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 120))
        let honestEx = UUID()
        guard case let .sendFrame(hb, _) = honestInit.start(nowMs: nowMs + 10),
              case let .sendFrame(_, hrb, hWait1) = responder.admitConnection(exchangeID: honestEx, source: honest, rawFrame: hb, nowMs: nowMs + 11).first,
              case let .sendFrame(hci, _) = honestInit.receive(rawFrame: hrb, nowMs: nowMs + 12) else {
            return XCTFail()
        }
        let stage = responder.receiveFrame(exchangeID: honestEx, waitToken: hWait1.token, rawFrame: hci, nowMs: nowMs + 13, wallNow: clock.now)
        guard stage.count == 2,
              case let .stagedPending(stagedCodeToken, pendingRev, _) = stage[0],
              case let .sendFrame(_, _, hWait2) = stage[1] else {
            return XCTFail("Expected staged pending + PairConfirmR")
        }
        XCTAssertEqual(stagedCodeToken, codeInfo.token)
        XCTAssertFalse(responder.hasActiveCode) // consumed!

        // Stale wait token from PairResp does nothing.
        XCTAssertEqual(responder.abort(exchangeID: honestEx, waitToken: hWait1.token, nowMs: nowMs + 14), [])
        XCTAssertEqual(responder.activeExchangeID, honestEx)

        // Abort with current wait token after PairConfirmR releases exchange, keeps staged pending, counts nothing.
        let afterConfirmAbort = responder.abort(exchangeID: honestEx, waitToken: hWait2.token, nowMs: nowMs + 15)
        XCTAssertEqual(afterConfirmAbort, [.closeExchange(exchangeID: honestEx, failure: .cancelled)])
        XCTAssertNil(responder.activeExchangeID)
        XCTAssertEqual(responder.currentTotalFailures, 0)
        XCTAssertEqual(responder.failureCount(forSource: honest), 0)
        XCTAssertEqual(try storeR.load().pending?.revision, pendingRev)

        // 3. 20 total aborts across 4 sources voids the code immediately.
        let (voidCodeInfo, _) = try responder.issueCode(nowMs: 50_000, explicitCode: code)
        var t: UInt64 = 50_010
        var lastAbortActions: [PairingResponderAction] = []
        for s in 1...4 {
            let src = "100.64.8.\(s)"
            for k in 1...Timing.maxPairingFailuresPerSource {
                var ini = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: UInt8((s * 17 + k) & 0xFF)))
                let ex = UUID()
                guard case let .sendFrame(ib, _) = ini.start(nowMs: t),
                      let frame = try? FrameCodec.decodeSingle(ib),
                      case let .sendFrame(_, _, wait) = responder.admitConnection(exchangeID: ex, source: src, frame: frame, nowMs: t + 1).first else {
                    return XCTFail("Expected admission for src \(src) attempt \(k)")
                }
                lastAbortActions = responder.abort(exchangeID: ex, waitToken: wait.token, nowMs: t + 2)
                t += 10
            }
        }
        XCTAssertEqual(lastAbortActions.count, 2)
        XCTAssertTrue(lastAbortActions.contains(.codeVoided(codeToken: voidCodeInfo.token)))
        XCTAssertFalse(responder.hasActiveCode)

        // 4. Stale abort at/after code expiry returns []; active abort at/after code expiry expires the code cleanly.
        let (expInfo, _) = try responder.issueCode(nowMs: 100_000, explicitCode: code)
        var expInit = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 42))
        let expEx = UUID()
        guard case let .sendFrame(eib, _) = expInit.start(nowMs: 100_000),
              case let .sendFrame(_, _, expWait) = responder.admitConnection(exchangeID: expEx, source: "100.64.7.7", rawFrame: eib, nowMs: 100_010).first else {
            return XCTFail()
        }
        XCTAssertEqual(
            responder.abort(exchangeID: expEx, waitToken: expWait.token + 1, nowMs: expInfo.expiresAtMs),
            []
        )
        XCTAssertTrue(responder.hasActiveCode)
        XCTAssertEqual(
            responder.abort(exchangeID: expEx, waitToken: expWait.token, nowMs: expInfo.expiresAtMs),
            [
                .codeExpired(codeToken: expInfo.token),
                .closeExchange(exchangeID: expEx, failure: .expired),
            ]
        )
        XCTAssertFalse(responder.hasActiveCode)
        XCTAssertNil(responder.activeExchangeID)
    }

    func testPairDoneAfterPendingExpiryClosesWithExpiredAndPurgesPending() throws {
        let clock = ManualWallClock()
        let idI = try makeID(0xD1)
        let idR = try makeID(0xD2)
        let ep = try endpoint()
        let code = try PairingCode.parse("0123-4567-89AB")

        let priorActive = try XCTUnwrap(
            PeerRecord(id: try makeID(0xDD), revision: UUID(), name: "PriorPad", key: Data(repeating: 0x33, count: 32), endpoint: nil)
        )
        let storeR = InMemoryPairingStore(active: [priorActive], now: clock.provider())
        let storeI = InMemoryPairingStore(now: clock.provider())
        var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 12))
        _ = try responder.issueCode(nowMs: 1_000, explicitCode: code)

        var initiator = PairingInitiator(localID: idI, localName: "iPad", endpoint: ep, code: code, store: storeI, random: SequenceRandomSource(start: 44))
        let ex = UUID()
        guard case let .sendFrame(ib, _) = initiator.start(nowMs: 1_000),
              case let .sendFrame(_, rb, waitC) = responder.admitConnection(exchangeID: ex, source: "100.64.0.2", rawFrame: ib, nowMs: 1_010).first,
              case let .sendFrame(ci, _) = initiator.receive(rawFrame: rb, nowMs: 1_020) else { return XCTFail() }
        let stage = responder.receiveFrame(exchangeID: ex, waitToken: waitC.token, rawFrame: ci, nowMs: 1_030, wallNow: clock.now)
        guard stage.count == 2,
              case let .sendFrame(_, cr, waitD) = stage[1],
              case let .completed(_, doneBytes) = initiator.receive(rawFrame: cr, nowMs: 1_040) else { return XCTFail() }

        // Wall clock jumps past the 10-minute pending expiry before PairDone arrives (within 5s monotonic wait).
        clock.advance(seconds: 600)
        let doneRes = responder.receiveFrame(exchangeID: ex, waitToken: waitD.token, rawFrame: doneBytes, nowMs: 1_050, wallNow: clock.now)
        XCTAssertEqual(doneRes, [.closeExchange(exchangeID: ex, failure: .expired)])
        XCTAssertEqual(try storeR.load().active.map(\.revision), [priorActive.revision])
        XCTAssertNil(try storeR.load().pending)
    }

    /// A stale `forget` targeting an expired pending revision MUST NOT match
    /// and MUST NOT cancel a newly issued pairing code or active pairing exchange, even when called
    /// directly without a preliminary `load()`. Tested against both InMemoryPairingStore and KeychainPairingStore.
    func testStaleForgetOfExpiredPendingPreservesNewCodeAndExchange() throws {
        func verify(name: String, makeStore: (ManualWallClock) -> any PairingStore) throws {
            let clock = ManualWallClock()
            let idI = try makeID(0xE1)
            let idR = try makeID(0xE2)
            let ep = try endpoint()
            let newCode = try PairingCode.parse("0123-4567-89AB")

            let activeRec = try XCTUnwrap(
                PeerRecord(id: try makeID(0xEA), revision: UUID(), name: "ActivePad", key: Data(repeating: 0x41, count: 32), endpoint: nil)
            )
            let stalePending = try XCTUnwrap(
                PeerRecord(id: idI, revision: UUID(), name: "StalePendingPad", key: Data(repeating: 0x42, count: 32), endpoint: nil)
            )

            let storeR = makeStore(clock)
            let storeI = InMemoryPairingStore(now: clock.provider())
            try storeR.replaceLocal(activeRec)
            let pendingExpiry = clock.now.addingTimeInterval(600)
            try storeR.stage(stalePending, expires: pendingExpiry)

            var responder = PairingResponder(localID: idR, localName: "Mac", store: storeR, random: SequenceRandomSource(start: 33))

            // Advance wall clock past pending expiry WITHOUT calling load(), then issue a new pairing code.
            clock.advance(seconds: 600)
            let (codeInfo, _) = try responder.issueCode(nowMs: 10_000, explicitCode: newCode)
            XCTAssertTrue(responder.hasActiveCode)

            // 1. Stale forget targeting expired pending while only a new code is active:
            //    must return .notMatched and preserve the newly issued code!
            let forgetWithCode = try responder.forget(revision: stalePending.revision)
            XCTAssertEqual(
                forgetWithCode,
                .notMatched(activeRevision: activeRec.revision),
                "\(name): stale forget of expired pending must not cancel newly issued code"
            )
            XCTAssertTrue(responder.hasActiveCode, "\(name): newly issued code must remain active")
            XCTAssertEqual(responder.activeCodeInfo?.token, codeInfo.token)

            // 2. Re-stage another pending record, expire it, start an active pairing exchange under the
            //    newly issued code, and issue stale forget targeting that expired pending revision:
            //    must return .notMatched and preserve BOTH the code and the in-flight exchange!
            let stalePending2 = try XCTUnwrap(
                PeerRecord(id: idI, revision: UUID(), name: "StalePendingPad2", key: Data(repeating: 0x43, count: 32), endpoint: nil)
            )
            try storeR.stage(stalePending2, expires: clock.now.addingTimeInterval(600))
            clock.advance(seconds: 600)

            var initiator = PairingInitiator(localID: idI, localName: "NewPad", endpoint: ep, code: newCode, store: storeI, random: SequenceRandomSource(start: 77))
            let exID = UUID()
            guard case let .sendFrame(initBytes, _) = initiator.start(nowMs: 10_100),
                  case let .sendFrame(_, respBytes, _) = responder.admitConnection(
                      exchangeID: exID,
                      source: "100.64.0.9",
                      rawFrame: initBytes,
                      nowMs: 10_110
                  ).first
            else {
                return XCTFail("\(name): expected new pairing exchange to be admitted")
            }
            XCTAssertFalse(respBytes.isEmpty)
            XCTAssertEqual(responder.activeExchangeID, exID)

            let forgetWithExchange = try responder.forget(revision: stalePending2.revision)
            XCTAssertEqual(
                forgetWithExchange,
                .notMatched(activeRevision: activeRec.revision),
                "\(name): stale forget of expired pending must not cancel active pairing exchange"
            )
            XCTAssertEqual(responder.activeExchangeID, exID, "\(name): in-flight exchange must remain live")
            XCTAssertEqual(responder.activeCodeInfo?.token, codeInfo.token)
            XCTAssertEqual(try storeR.load().active.map(\.revision), [activeRec.revision])
            XCTAssertNil(try storeR.load().pending)
        }

        try verify(name: "InMemory") { clock in
            InMemoryPairingStore(now: clock.provider())
        }
        try verify(name: "Keychain") { clock in
            KeychainPairingStore(backend: MockKeychainBackend(), now: clock.provider())
        }
    }
}
