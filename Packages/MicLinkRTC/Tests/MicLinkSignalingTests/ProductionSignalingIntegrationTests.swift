// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation
import MicLinkCore
@testable import MicLinkSignaling
import XCTest

/// Deterministic RandomSource feeding fixed byte chunks (used to verify exact wire-protocol worked-vector bytes
/// through the production `SignalingClient` and `SignalingListener` adapters).
private final class DeterministicRandomSource: RandomSource, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]

    init(chunks: [Data]) {
        self.chunks = chunks
    }

    func bytes(count: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !chunks.isEmpty else {
            throw PairingCodeError.randomFailure
        }
        let next = chunks.removeFirst()
        guard next.count == count else {
            throw PairingCodeError.randomFailure
        }
        return next
    }
}

/// Integrated end-to-end tests using ONLY the production adapters on both sides
/// (`CoreServerSignalingCodec` + `CoreCredentialExecutor` + `SignalingListener` on Mac,
/// `CoreClientPairingCodec` + `CoreClientSessionCodec` + `SignalingClient` on iPad)
/// with Core's `InMemoryPairingStore` and loopback-style / live BSD transports.
final class ProductionSignalingIntegrationTests: XCTestCase {
    private static let serverIP = "100.64.0.1"
    private static let clientIP = "100.64.0.20"
    private static let otherClientIP = "100.64.0.21"
    private static let port: UInt16 = 47_611

    private static let idI = DeviceID(bytes: Array(0x40...0x4F))!
    private static let idR = DeviceID(bytes: Array(0x50...0x5F))!

    private var serverIP: String { Self.serverIP }
    private var clientIP: String { Self.clientIP }
    private var otherClientIP: String { Self.otherClientIP }
    private var port: UInt16 { Self.port }
    private var idI: DeviceID { Self.idI }
    private var idR: DeviceID { Self.idR }

    private static func waitUntil(
        timeoutSeconds: Double = 15.0,
        pollIntervalMs: Int64 = 5,
        _ predicate: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(pollIntervalMs))
        }
        return await predicate()
    }

    // MARK: - 1. E2E Pairing + Worked Vectors Wire Interoperability

    private static func loadWorkedVectorsJSON() throws -> [String: String] {
        // Walk up from .../Packages/MicLinkRTC/Tests/MicLinkSignalingTests/ProductionSignalingIntegrationTests.swift
        // to the repository root and load Tools/sigcheck/vectors.json directly.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 {
            url.deleteLastPathComponent()
        }
        let vectorsURL = url.appendingPathComponent("Tools/sigcheck/vectors.json")
        let data = try Data(contentsOf: vectorsURL)
        let decoded = try JSONSerialization.jsonObject(with: data) as? [String: String]
        return try XCTUnwrap(decoded, "Failed to parse Tools/sigcheck/vectors.json at \(vectorsURL.path)")
    }

    private static func independentSignedReplyFrame(
        frameType: UInt8,
        bodyWithoutTag: Data,
        kri: Data,
        sigDomain: Data,
        idI: Data,
        idR: Data,
        cn: Data,
        sn: Data,
        offerWireFrame: Data
    ) -> Data {
        // prev = SHA256(Offer body including tag, excluding 4-byte length prefix and 1-byte type)
        let offerBodyWithTag = Data(offerWireFrame.dropFirst(5))
        let prevHash = Data(SHA256.hash(data: offerBodyWithTag))

        // tagInput = lp(sig) | "R"(0x52) | frameType | idI | idR | cn | sn | prevHash | bodyWithoutTag
        var tagInput = Data()
        tagInput.append(UInt8((sigDomain.count >> 8) & 0xFF))
        tagInput.append(UInt8(sigDomain.count & 0xFF))
        tagInput.append(sigDomain)
        tagInput.append(0x52) // "R" responder -> initiator
        tagInput.append(frameType)
        tagInput.append(idI)
        tagInput.append(idR)
        tagInput.append(cn)
        tagInput.append(sn)
        tagInput.append(prevHash)
        tagInput.append(bodyWithoutTag)

        let mac = HMAC<SHA256>.authenticationCode(for: tagInput, using: SymmetricKey(data: kri))
        let tag = Data(mac)

        let payloadLength = UInt32(1 + bodyWithoutTag.count + tag.count)
        var wire = Data(capacity: 4 + Int(payloadLength))
        wire.append(UInt8((payloadLength >> 24) & 0xFF))
        wire.append(UInt8((payloadLength >> 16) & 0xFF))
        wire.append(UInt8((payloadLength >> 8) & 0xFF))
        wire.append(UInt8(payloadLength & 0xFF))
        wire.append(frameType)
        wire.append(bodyWithoutTag)
        wire.append(tag)
        return wire
    }

    func testEndToEndPairingAndSessionMatchWorkedVectorsByteForByte() async throws {
        let v = try Self.loadWorkedVectorsJSON()
        XCTAssertEqual(v.count, 40, "Expected all 40 golden fields in Tools/sigcheck/vectors.json")

        let clock = ContinuousSignalingClock()
        let codeStr = try XCTUnwrap(String(data: try XCTUnwrap(Data(hexString: try XCTUnwrap(v["code"]))), encoding: .utf8))
        let code = try PairingCode.parse(codeStr)
        let endpoint = try PairingEndpoint(host: serverIP, port: port)

        let skI = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["skI"])))
        let skR = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["skR"])))
        let idIData = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["idI"])))
        let idRData = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["idR"])))
        let vecIdI = try XCTUnwrap(DeviceID(bytes: Array(idIData)))
        let vecIdR = try XCTUnwrap(DeviceID(bytes: Array(idRData)))
        let nI = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["nI"])))
        let nR = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["nR"])))
        let clientNonce = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["cn"])))
        let serverNonce = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["sn"])))
        let sessionBytes = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["session"])))
        let vectorSession = try XCTUnwrap(WireUUID.decode(sessionBytes, requireV4: true))
        let vectorSDP = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["sdp"])))

        let expectedK = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["K"])))
        let expectedKRI = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["KRI"])))
        let expectedSigDomain = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["sig"])))
        let expectedPairInit = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["PairInit"])))
        let expectedPairResp = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["PairResp"])))
        let expectedPairConfirmI = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["PairConfirmI"])))
        let expectedPairConfirmR = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["PairConfirmR"])))
        let expectedPairDone = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["PairDone"])))
        let expectedHello = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["Hello"])))
        let expectedChallenge = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["Challenge"])))
        let expectedOffer = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["Offer"])))

        let clientStore = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore()
        let promotedExp = expectation(description: "server promoted credential via PairDone")
        let promotedRevBox = LockedBox<UUID?>(nil)

        // Feed server RNG for Pairing (skR, nR) and Session #1 Answer (sn).
        let executor = CoreCredentialExecutor(
            localID: vecIdR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            random: DeterministicRandomSource(chunks: [skR, nR, serverNonce]),
            callbacks: CoreServerCallbacks(
                onPromoted: { rev, invalidated in
                    XCTAssertTrue(invalidated.isEmpty)
                    promotedRevBox.withLock { $0 = rev }
                    promotedExp.fulfill()
                }
            )
        )
        _ = try await executor.issuePairingCode(explicitCode: code)

        let listenerFactory = MockTransportListenerFactory()
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let answerSDP = Data("v=0\r\ns=answer\r\n".utf8)
        let replyMode = LockedBox<Reply>(.answer(answerSDP))
        let offerReceivedExpBox = LockedBox<XCTestExpectation?>(nil)

        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, peer, _, session, boundary, sdp in
                    XCTAssertEqual(peer, vecIdI)
                    XCTAssertEqual(session, vectorSession)
                    XCTAssertEqual(sdp, vectorSDP)
                    XCTAssertEqual(boundary, LinkBoundary(local: Self.serverIP, remote: Self.clientIP, index: 11))
                    offerReceivedExpBox.value?.fulfill()
                    let chosenReply = replyMode.value
                    Task {
                        if case .answer(let ansSDP) = chosenReply {
                            _ = await listenerBox.value?.commitAnswer(
                                linkID: linkID,
                                ticket: ticket,
                                session: session,
                                sdp: ansSDP
                            ) { _ in .commit }
                        } else if let nonAnswer = NonAnswerReply(chosenReply) {
                            _ = await listenerBox.value?.reply(
                                linkID: linkID,
                                ticket: ticket,
                                session: session,
                                reply: nonAnswer
                            )
                        }
                    }
                }
            )
        )
        listenerBox.withLock { $0 = listener }
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let pairLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)

        let client = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(pairLoop.server)
                return pairLoop.client
            },
            clock: clock
        )

        // 1. Complete E2E pairing and compare EVERY serialized wire frame (including 4-byte length prefix)
        //    byte-for-byte against Tools/sigcheck/vectors.json!
        let pairingCodec = CoreClientPairingCodec(
            localID: vecIdI,
            localName: "iPad",
            endpoint: endpoint,
            code: code,
            store: clientStore,
            clock: clock,
            random: DeterministicRandomSource(chunks: [skI, nI])
        )
        let pairOutcome = await client.pair(host: serverIP, port: port, codec: pairingCodec)
        guard case .completed(let clientRev, let returnedBoundary) = pairOutcome else {
            XCTFail("Expected .completed pairing, got \(pairOutcome)")
            await listener.stop()
            return
        }
        XCTAssertEqual(returnedBoundary, clientBoundary)
        await fulfillment(of: [promotedExp], timeout: 10.0)

        XCTAssertEqual(pairLoop.client.sentRawWireFrames.count, 3, "Expected exactly PairInit, PairConfirmI, PairDone")
        XCTAssertEqual(pairLoop.client.sentRawWireFrames[0], expectedPairInit, "PairInit wire bytes must match vectors.json")
        XCTAssertEqual(pairLoop.client.sentRawWireFrames[1], expectedPairConfirmI, "PairConfirmI wire bytes must match vectors.json")
        XCTAssertEqual(pairLoop.client.sentRawWireFrames[2], expectedPairDone, "PairDone wire bytes must match vectors.json")

        XCTAssertEqual(pairLoop.server.sentRawWireFrames.count, 2, "Expected exactly PairResp, PairConfirmR")
        XCTAssertEqual(pairLoop.server.sentRawWireFrames[0], expectedPairResp, "PairResp wire bytes must match vectors.json")
        XCTAssertEqual(pairLoop.server.sentRawWireFrames[1], expectedPairConfirmR, "PairConfirmR wire bytes must match vectors.json")

        // Verify derived pairing key K matches vectors.json byte-for-byte on BOTH stores!
        let clientRec = try XCTUnwrap(try clientStore.load().active.first)
        let serverRec = try XCTUnwrap(try serverStore.load().active.first)
        XCTAssertEqual(clientRec.revision, clientRev)
        XCTAssertEqual(serverRec.revision, promotedRevBox.value)
        XCTAssertEqual(clientRec.key, expectedK, "Client pairing key must match vectors.json K")
        XCTAssertEqual(serverRec.key, expectedK, "Server pairing key must match vectors.json K")

        // 2. Session #1 (Answer): compare EVERY serialized wire frame (Hello, Challenge, Offer, Answer)
        //    including 4-byte length prefixes and terminal Answer reply!
        let offer1Exp = expectation(description: "authenticated vector Offer 1 received")
        offerReceivedExpBox.withLock { $0 = offer1Exp }
        replyMode.withLock { $0 = .answer(answerSDP) }

        let sessionLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let sessionClient = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(sessionLoop.server)
                return sessionLoop.client
            },
            clock: clock
        )
        let sessionCodec = CoreClientSessionCodec(
            localID: vecIdI,
            pinnedPeer: clientRec,
            store: clientStore,
            clock: clock,
            random: DeterministicRandomSource(chunks: [clientNonce])
        )

        guard case .success(let channel) = await sessionClient.openSession(host: serverIP, port: port, codec: sessionCodec) else {
            XCTFail("Expected openSession 1 to succeed")
            await listener.stop()
            return
        }
        let negOutcome = await channel.negotiate(session: vectorSession, offerSDP: vectorSDP)
        await fulfillment(of: [offer1Exp], timeout: 10.0)
        XCTAssertEqual(negOutcome, .success(answerSDP))

        XCTAssertEqual(sessionLoop.client.sentRawWireFrames.count, 2, "Expected exactly Hello, Offer")
        XCTAssertEqual(sessionLoop.client.sentRawWireFrames[0], expectedHello, "Hello wire bytes must match vectors.json")
        XCTAssertEqual(sessionLoop.client.sentRawWireFrames[1], expectedOffer, "Offer wire bytes must match vectors.json")

        var expectedAnswerBodyNoTag = Data()
        expectedAnswerBodyNoTag.append(sessionBytes)
        expectedAnswerBodyNoTag.append(UInt8((answerSDP.count >> 8) & 0xFF))
        expectedAnswerBodyNoTag.append(UInt8(answerSDP.count & 0xFF))
        expectedAnswerBodyNoTag.append(answerSDP)
        let expectedAnswerWire = Self.independentSignedReplyFrame(
            frameType: FrameType.answer.rawValue,
            bodyWithoutTag: expectedAnswerBodyNoTag,
            kri: expectedKRI,
            sigDomain: expectedSigDomain,
            idI: idIData,
            idR: idRData,
            cn: clientNonce,
            sn: serverNonce,
            offerWireFrame: expectedOffer
        )
        XCTAssertEqual(
            expectedAnswerWire,
            try XCTUnwrap(Data(hexString: "000000421300112233445546778899aabbccddeeff000f763d300d0a733d616e737765720d0ae5b8f00d121ed82405f7dcc7030530fb6724232ae85313a9f31f1036e213741e")),
            "Independent Answer vector calculation must match golden wire-protocol bytes"
        )

        XCTAssertEqual(sessionLoop.server.sentRawWireFrames.count, 2, "Expected exactly Challenge, Answer")
        XCTAssertEqual(sessionLoop.server.sentRawWireFrames[0], expectedChallenge, "Challenge wire bytes must match vectors.json")
        XCTAssertEqual(sessionLoop.server.sentRawWireFrames[1], expectedAnswerWire, "Answer wire bytes must match independent wire-protocol vector")

        // 3. Session #2 (Signed Reject(noCandidate = 7)): run on a fresh executor/ChallengeRegistry
        //    sharing the same paired serverStore so the worked-vector serverNonce is not rejected as a replay,
        //    and compare EVERY serialized wire frame including 4-byte prefixes and terminal Reject(7)!
        await listener.stop()
        let offer2Exp = expectation(description: "authenticated vector Offer 2 received")
        let executor2 = CoreCredentialExecutor(
            localID: vecIdR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            random: DeterministicRandomSource(chunks: [serverNonce])
        )
        let listener2Factory = MockTransportListenerFactory()
        let listener2Box = LockedBox<SignalingListener?>(nil)
        let listener2 = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor2),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listener2Factory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, peer, _, session, _, sdp in
                    XCTAssertEqual(peer, vecIdI)
                    XCTAssertEqual(session, vectorSession)
                    XCTAssertEqual(sdp, vectorSDP)
                    offer2Exp.fulfill()
                    Task {
                        _ = await listener2Box.value?.reply(
                            linkID: linkID,
                            ticket: ticket,
                            session: session,
                            reply: .noCandidate
                        )
                    }
                }
            )
        )
        listener2Box.withLock { $0 = listener2 }
        _ = await listener2.reconcile(token: 1, port: port)
        let mockListener2 = listener2Factory.created.value[0]

        let rejectLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let rejectClient = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener2.accept(rejectLoop.server)
                return rejectLoop.client
            },
            clock: clock
        )
        let rejectCodec = CoreClientSessionCodec(
            localID: vecIdI,
            pinnedPeer: clientRec,
            store: clientStore,
            clock: clock,
            random: DeterministicRandomSource(chunks: [clientNonce])
        )

        guard case .success(let rejectChannel) = await rejectClient.openSession(host: serverIP, port: port, codec: rejectCodec) else {
            XCTFail("Expected openSession 2 to succeed")
            await listener2.stop()
            return
        }
        let rejectOutcome = await rejectChannel.negotiate(session: vectorSession, offerSDP: vectorSDP)
        await fulfillment(of: [offer2Exp], timeout: 10.0)
        XCTAssertEqual(rejectOutcome, .failure(.noCandidate))

        var expectedRejectBodyNoTag = Data()
        expectedRejectBodyNoTag.append(sessionBytes)
        expectedRejectBodyNoTag.append(SessionRejectReason.noCandidate.rawValue)
        let expectedRejectWire = Self.independentSignedReplyFrame(
            frameType: FrameType.reject.rawValue,
            bodyWithoutTag: expectedRejectBodyNoTag,
            kri: expectedKRI,
            sigDomain: expectedSigDomain,
            idI: idIData,
            idR: idRData,
            cn: clientNonce,
            sn: serverNonce,
            offerWireFrame: expectedOffer
        )
        XCTAssertEqual(
            expectedRejectWire,
            try XCTUnwrap(Data(hexString: "000000321400112233445546778899aabbccddeeff0765a1a998b4f8f2613db351e4903e085b4e7668abb78e09cfe2b217798836e9ee")),
            "Independent Reject(7) vector calculation must match golden wire-protocol bytes"
        )

        XCTAssertEqual(rejectLoop.client.sentRawWireFrames.count, 2, "Expected exactly Hello, Offer")
        XCTAssertEqual(rejectLoop.client.sentRawWireFrames[0], expectedHello, "Session 2 Hello wire bytes must match vectors.json")
        XCTAssertEqual(rejectLoop.client.sentRawWireFrames[1], expectedOffer, "Session 2 Offer wire bytes must match vectors.json")
        XCTAssertEqual(rejectLoop.server.sentRawWireFrames.count, 2, "Expected exactly Challenge, Reject(7)")
        XCTAssertEqual(rejectLoop.server.sentRawWireFrames[0], expectedChallenge, "Session 2 Challenge wire bytes must match vectors.json")
        XCTAssertEqual(rejectLoop.server.sentRawWireFrames[1], expectedRejectWire, "Reject(7) wire bytes must match independent wire-protocol vector")

        // 4. Session #3 (Terminal RejectPlain(notRecognised = 1) after credential forgotten):
        _ = try await executor2.revokeDevice(revision: serverRec.revision)
        let plainLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let plainClient = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener2.accept(plainLoop.server)
                return plainLoop.client
            },
            clock: clock
        )
        let plainCodec = CoreClientSessionCodec(
            localID: vecIdI,
            pinnedPeer: clientRec,
            store: clientStore,
            clock: clock,
            random: DeterministicRandomSource(chunks: [clientNonce])
        )
        let plainOpenRes = await plainClient.openSession(host: serverIP, port: port, codec: plainCodec)
        if case .failure(let err) = plainOpenRes {
            XCTAssertEqual(err, .notRecognised)
        } else {
            XCTFail("Expected openSession after forgetCredential to receive RejectPlain(notRecognised)")
        }
        XCTAssertEqual(plainLoop.client.sentRawWireFrames, [expectedHello])
        XCTAssertEqual(
            plainLoop.server.sentRawWireFrames,
            [try XCTUnwrap(Data(hexString: "000000021f01"))],
            "Terminal RejectPlain(1) wire bytes including 4-byte prefix must be 000000021f01"
        )

        await listener2.stop()
    }

    // MARK: - 1b. Default Clocks Constructed More Than Five Seconds Apart

    func testDefaultClocksAcrossClientCodecsAndListenerSeparatedByOverFiveSeconds() async throws {
        let code = try PairingCode.parse("0123-4567-89AB")
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let clientStore = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore()

        // Construct default clock, client, and listener1 (with executor1) at t = 0 using their default clocks.
        let clockAtStart = ContinuousSignalingClock()
        let listenerFactory1 = MockTransportListenerFactory()
        let listener1Box = LockedBox<SignalingListener?>(nil)
        let answerSDP = Data("v=0\r\ns=default-clock-ok\r\n".utf8)
        let offer1Exp = expectation(description: "session offer received on t=0 listener with t=5.2s client codecs")
        let promoted1Exp = expectation(description: "pairing promoted on t=0 executor with t=5.2s client codec")

        let executor1 = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            callbacks: CoreServerCallbacks(onPromoted: { _, _ in promoted1Exp.fulfill() })
        )
        let listener1 = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor1),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory1,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    offer1Exp.fulfill()
                    Task {
                        _ = await listener1Box.value?.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: answerSDP) { _ in .commit }
                    }
                }
            )
        )
        listener1Box.withLock { $0 = listener1 }
        _ = await listener1.reconcile(token: 1, port: port)
        let mockListener1 = listenerFactory1.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let activeMockListener = LockedBox<MockTransportListener>(mockListener1)
        let client = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
                activeMockListener.value.accept(pair.server)
                return pair.client
            }
        )

        // Wait more than Timing.frameWaitTimeoutMs (5000 ms) before constructing the codecs and a second
        // executor/listener with their default clocks. Independent per-instance origins disagree by > 5 s
        // and expire immediately.
        try await Task.sleep(for: .milliseconds(5_200))

        let clockAfterDelay = ContinuousSignalingClock()
        // Bracket the new clock's reading between two readings of the original clock: proves shared origin
        // monotonically with zero sensitivity to thread preemption between samples.
        let beforeMs = clockAtStart.nowMs()
        let newClockMs = clockAfterDelay.nowMs()
        let afterMs = clockAtStart.nowMs()
        XCTAssertGreaterThanOrEqual(
            newClockMs,
            beforeMs,
            "Default ContinuousSignalingClock instances must share one process-wide origin (new=\(newClockMs) < before=\(beforeMs))"
        )
        XCTAssertLessThanOrEqual(
            newClockMs,
            afterMs,
            "Default ContinuousSignalingClock instances must share one process-wide origin (new=\(newClockMs) > after=\(afterMs))"
        )

        // 1. t=0 listener/executor + t=0 client + t=5.2s client codecs (pairing + session).
        _ = try await executor1.issuePairingCode(explicitCode: code)
        let pairingCodec = CoreClientPairingCodec(
            localID: idI,
            localName: "iPad",
            endpoint: endpoint,
            code: code,
            store: clientStore
        )
        let pairRes = await client.pair(host: serverIP, port: port, codec: pairingCodec)
        guard case .completed = pairRes else {
            XCTFail("Pairing failed when client/listener and pairing codec defaults were constructed >5s apart: \(pairRes)")
            await listener1.stop()
            return
        }
        await fulfillment(of: [promoted1Exp], timeout: 10.0)

        let pinnedPeer = try XCTUnwrap(try clientStore.load().active.first)
        let sessionCodec = CoreClientSessionCodec(
            localID: idI,
            pinnedPeer: pinnedPeer,
            store: clientStore
        )
        guard case .success(let channel) = await client.openSession(host: serverIP, port: port, codec: sessionCodec) else {
            XCTFail("openSession failed when client/listener and session codec defaults were constructed >5s apart")
            await listener1.stop()
            return
        }
        let negRes = await channel.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offer\r\n".utf8))
        await fulfillment(of: [offer1Exp], timeout: 10.0)
        XCTAssertEqual(negRes, .success(answerSDP))
        await listener1.stop()

        // 2. t=0 client + t=5.2s executor2/listener2 (using the same paired credential store).
        let listenerFactory2 = MockTransportListenerFactory()
        let listener2Box = LockedBox<SignalingListener?>(nil)
        let offer2Exp = expectation(description: "session offer received on t=5.2s listener from t=0 client")
        let executor2 = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore
        )
        let listener2 = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor2),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory2,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    offer2Exp.fulfill()
                    Task {
                        _ = await listener2Box.value?.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: answerSDP) { _ in .commit }
                    }
                }
            )
        )
        listener2Box.withLock { $0 = listener2 }
        _ = await listener2.reconcile(token: 1, port: port)
        activeMockListener.withLock { $0 = listenerFactory2.created.value[0] }

        let sessionCodec2 = CoreClientSessionCodec(
            localID: idI,
            pinnedPeer: pinnedPeer,
            store: clientStore
        )
        guard case .success(let channel2) = await client.openSession(host: serverIP, port: port, codec: sessionCodec2) else {
            XCTFail("openSession failed between t=0 client and t=5.2s listener/executor")
            await listener2.stop()
            return
        }
        let negRes2 = await channel2.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offer2\r\n".utf8))
        await fulfillment(of: [offer2Exp], timeout: 10.0)
        XCTAssertEqual(negRes2, .success(answerSDP))

        await listener2.stop()
    }

    // MARK: - 2. E2E Session with Maximum-Size SDP (65,485 bytes both ways)

    func testEndToEndSessionWithMaximumSizeSDP() async throws {
        let clock = ContinuousSignalingClock()
        let code = try PairingCode.parse("ABCD-EFGH-2345")
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let clientStore = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore()
        let promotedExp = expectation(description: "paired")

        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(onPromoted: { _, _ in promotedExp.fulfill() })
        )
        _ = try await executor.issuePairingCode(explicitCode: code)

        let offerPrefix = "v=0\r\no=- 1 1 IN IP4 \(clientIP)\r\n"
        let answerPrefix = "v=0\r\no=- 2 2 IN IP4 \(serverIP)\r\n"
        let maxOfferSDP = Data((offerPrefix + String(repeating: "a", count: Timing.maxSDPBytes - offerPrefix.utf8.count)).utf8)
        let maxAnswerSDP = Data((answerPrefix + String(repeating: "b", count: Timing.maxSDPBytes - answerPrefix.utf8.count)).utf8)
        XCTAssertEqual(maxOfferSDP.count, Timing.maxSDPBytes)
        XCTAssertEqual(maxAnswerSDP.count, Timing.maxSDPBytes)

        let listenerFactory = MockTransportListenerFactory()
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let repliedExp = expectation(description: "max SDP answer replied")

        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, sdp in
                    XCTAssertEqual(sdp, maxOfferSDP)
                    Task {
                        _ = await listenerBox.value?.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: maxAnswerSDP) { _ in .commit }
                    }
                },
                onReplied: { _, _, res in
                    if case .failure(let err) = res { XCTFail("Expected reply success, got \(err)") }
                    repliedExp.fulfill()
                }
            )
        )
        listenerBox.withLock { $0 = listener }
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let client = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
                mockListener.accept(pair.server)
                return pair.client
            },
            clock: clock
        )

        let pairRes = await client.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: clientStore, clock: clock)
        )
        guard case .completed = pairRes else {
            XCTFail("Expected pairing success, got \(pairRes)")
            await listener.stop()
            return
        }
        await fulfillment(of: [promotedExp], timeout: 10.0)

        let pinnedPeer = try XCTUnwrap(try clientStore.load().active.first)
        guard case .success(let channel) = await client.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: pinnedPeer, store: clientStore, clock: clock)
        ) else {
            XCTFail("Expected openSession success")
            await listener.stop()
            return
        }
        let negRes = await channel.negotiate(session: UUID(), offerSDP: maxOfferSDP)
        await fulfillment(of: [repliedExp], timeout: 10.0)
        XCTAssertEqual(negRes, .success(maxAnswerSDP))

        await listener.stop()
    }

    // MARK: - 3. Lost PairDone Followed by a Working Session (Promotes Pending & Invalidates Prior Active)

    func testEndToEndLostPairDoneFollowedByWorkingSession() async throws {
        let clock = ContinuousSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let oldRev = UUID()
        let oldKey = Data(repeating: 0x77, count: 32)
        let oldServerRec = PeerRecord(id: idI, revision: oldRev, name: "iPad-Old", key: oldKey, endpoint: nil)!
        let oldClientRec = PeerRecord(id: idR, revision: oldRev, name: "Mac", key: oldKey, endpoint: endpoint.canonicalString)!

        let clientStore = InMemoryPairingStore(active: [oldClientRec])
        let serverStore = InMemoryPairingStore(active: [oldServerRec])

        // Record exact event order: promotion MUST execute BEFORE onOffer dispatch!
        let eventOrder = LockedBox<[String]>([])
        let promotedInvalidated = LockedBox<[UUID]>([])
        let offerExp = expectation(description: "session offer admitted after promoting pending")
        let repliedExp = expectation(description: "session answer delivered")

        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(
                onPromoted: { _, invalidated in
                    promotedInvalidated.withLock { $0 = invalidated }
                    eventOrder.withLock { $0.append("promoted") }
                }
            )
        )
        let code = try PairingCode.parse("2345-6789-ABCD")
        _ = try await executor.issuePairingCode(explicitCode: code)

        let listenerFactory = MockTransportListenerFactory()
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let answerSDP = Data("v=0\r\ns=promoted-session\r\n".utf8)

        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    eventOrder.withLock { $0.append("onOffer") }
                    offerExp.fulfill()
                    Task {
                        _ = await listenerBox.value?.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: answerSDP) { _ in .commit }
                    }
                },
                onReplied: { _, _, res in
                    if case .failure(let err) = res { XCTFail("Expected reply success, got \(err)") }
                    repliedExp.fulfill()
                }
            )
        )
        listenerBox.withLock { $0 = listener }
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)

        // Step 1: Pair over a transport that drops the final PairDone write!
        let dropPairDoneClient = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                let pair = LoopbackConnectionPair(
                    clientBoundary: clientBoundary,
                    serverBoundary: serverBoundary,
                    dropClientFinalWriteWith: .unavailable
                )
                mockListener.accept(pair.server)
                return pair.client
            },
            clock: clock
        )

        let pairRes = await dropPairDoneClient.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(localID: idI, localName: "iPad-New", endpoint: endpoint, code: code, store: clientStore, clock: clock)
        )
        guard case .completedUnconfirmedPairDone(let newClientRev, _, let deliveryErr) = pairRes else {
            XCTFail("Expected .completedUnconfirmedPairDone, got \(pairRes)")
            await listener.stop()
            return
        }
        XCTAssertEqual(deliveryErr, .unavailable)
        _ = await Self.waitUntil(timeoutSeconds: 10.0) { await listener.pendingConnectionCount == 0 }

        // Verify Mac still holds old active AND staged pending (not yet promoted).
        let serverBeforeSession = try serverStore.load()
        XCTAssertEqual(serverBeforeSession.active.map(\.revision), [oldRev])
        let stagedPending = try XCTUnwrap(serverBeforeSession.pending)

        // Step 2: Client establishes a normal Session using its newly committed revision!
        let normalClient = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
                mockListener.accept(pair.server)
                return pair.client
            },
            clock: clock
        )

        let newClientRecord = try XCTUnwrap(try clientStore.load().active.first)
        XCTAssertEqual(newClientRecord.revision, newClientRev)

        guard case .success(let ch) = await normalClient.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: newClientRecord, store: clientStore, clock: clock)
        ) else {
            XCTFail("Expected openSession to succeed under pending credential")
            await listener.stop()
            return
        }
        let negRes = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offer\r\n".utf8))
        await fulfillment(of: [offerExp, repliedExp], timeout: 10.0)

        XCTAssertEqual(negRes, .success(answerSDP), "Session must succeed and promote pending credential after lost PairDone")
        XCTAssertEqual(eventOrder.value, ["promoted", "onOffer"], "Promotion must run BEFORE onOffer dispatch")
        XCTAssertEqual(promotedInvalidated.value, [oldRev], "Old active revision must be reported as invalidated")

        let serverAfterSession = try serverStore.load()
        XCTAssertEqual(serverAfterSession.active.map(\.revision), [stagedPending.revision])
        XCTAssertNil(serverAfterSession.pending)

        await listener.stop()
    }

    // MARK: - 4. Revision Replaced While Answering (Full E2E Re-Pairing Race)

    func testEndToEndRevisionReplacedByNewPairingWhileAnswering() async throws {
        let clock = ContinuousSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let client1Store = InMemoryPairingStore()
        let client2Store = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore()

        let promo1 = expectation(description: "device 1 paired")
        let promo2 = expectation(description: "device 2 paired while device 1 answering")
        let promoCount = LockedBox<Int>(0)

        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(
                onPromoted: { _, _ in
                    let count = promoCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if count == 1 { promo1.fulfill() }
                    else if count == 2 { promo2.fulfill() }
                }
            )
        )

        let listenerFactory = MockTransportListenerFactory()
        let offerHeldExp = expectation(description: "device 1 offer held")
        let ticketCancelledExp = expectation(description: "device 1 ticket invalidated immediately on device 2 promotion")
        let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let repliedCount = LockedBox<Int>(0)

        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP, otherClientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    heldOffer.withLock { $0 = (linkID, ticket, session) }
                    offerHeldExp.fulfill()
                },
                onTicketCancelled: { _, ticket in
                    if ticket == heldOffer.value?.ticket {
                        ticketCancelledExp.fulfill()
                    }
                },
                onReplied: { _, _, _ in
                    repliedCount.withLock { $0 += 1 }
                }
            )
        )
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        func makeClient(ip: String, index: UInt32) -> SignalingClient {
            SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: index, address: ip),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    let pair = LoopbackConnectionPair(
                        clientBoundary: LinkBoundary(local: ip, remote: Self.serverIP, index: index),
                        serverBoundary: LinkBoundary(local: Self.serverIP, remote: ip, index: 11)
                    )
                    mockListener.accept(pair.server)
                    return pair.client
                },
                clock: clock
            )
        }

        let client1 = makeClient(ip: clientIP, index: 12)
        let client2 = makeClient(ip: otherClientIP, index: 13)

        // 1. Pair device 1.
        let code1 = try PairingCode.parse("1111-2222-3333")
        _ = try await executor.issuePairingCode(explicitCode: code1)
        let pair1 = await client1.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(localID: idI, localName: "iPad1", endpoint: endpoint, code: code1, store: client1Store, clock: clock)
        )
        guard case .completed = pair1 else { XCTFail("Expected device 1 pair"); await listener.stop(); return }
        await fulfillment(of: [promo1], timeout: 10.0)

        // 2. Device 1 opens session and sends Offer (ticket held while Receiver prepares Answer).
        let rec1 = try XCTUnwrap(try client1Store.load().active.first)
        guard case .success(let ch1) = await client1.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: rec1, store: client1Store, clock: clock)
        ) else {
            XCTFail("Expected openSession for device 1")
            await listener.stop()
            return
        }
        let neg1Task = Task {
            await ch1.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offer1\r\n".utf8))
        }
        await fulfillment(of: [offerHeldExp], timeout: 10.0)

        // 3. While Receiver is answering device 1, device 2 pairs and replaces active revision!
        //    Promotion MUST immediately invalidate device 1's held ticket and transmit RejectPlain(1).
        let idI2 = DeviceID(bytes: Array(0x60...0x6F))!
        let code2 = try PairingCode.parse("4444-5555-6666")
        _ = try await executor.issuePairingCode(explicitCode: code2)
        let pair2 = await client2.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(localID: idI2, localName: "iPad2", endpoint: endpoint, code: code2, store: client2Store, clock: clock)
        )
        guard case .completed = pair2 else { XCTFail("Expected device 2 pair"); await listener.stop(); return }
        await fulfillment(of: [promo2, ticketCancelledExp], timeout: 10.0)

        let client1NegRes = await neg1Task.value
        XCTAssertEqual(client1NegRes, .failure(.notRecognised))

        // 4. Racing Receiver commitAnswer for device 1's stale ticket MUST refuse with .notRecognised
        //    WITHOUT running the Receiver commit closure and without double-completing the ticket!
        let held1 = try XCTUnwrap(heldOffer.value)
        let commitCalled = LockedBox<Bool>(false)
        let replyRes = await listener.commitAnswer(
            linkID: held1.linkID,
            ticket: held1.ticket,
            session: held1.session,
            sdp: Data("v=0\r\ns=stale-answer\r\n".utf8)
        ) { _ in
            commitCalled.withLock { $0 = true }
            return .commit
        }

        XCTAssertFalse(commitCalled.value, "Receiver commit closure must NOT run for a replaced revision's ticket")
        if case .failure(let err) = replyRes {
            XCTAssertEqual(err, .notRecognised)
        } else {
            XCTFail("Expected commitAnswer() to return .failure(.notRecognised) after revision replacement")
        }
        XCTAssertEqual(repliedCount.value, 0, "Already-cancelled ticket must be completed at most once")

        await listener.stop()
    }

    // MARK: - 4b. Atomic Answer Commit Ordering, Identity Validation, Same-Step Enqueue, and Forget Invalidation

    func testAtomicAnswerCommitChecksRevisionBeforeClosureEnqueuesInSameStepAndInvalidatesReplacedTickets() async throws {
        let clock = ContinuousSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)

        // Subcase A & B & C: Mismatched link/session refused without commit; Receiver closure receives full
        // context and can refuse with signed Reject(.busy); active revision replaced in store causes Core
        // to reject BEFORE Receiver commit closure runs.
        do {
            let rev1 = UUID()
            let key1 = Data(repeating: 0x31, count: 32)
            let serverRec1 = PeerRecord(id: idI, revision: rev1, name: "iPad", key: key1, endpoint: nil)!
            let clientRec1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: endpoint.canonicalString)!
            let clientStore = InMemoryPairingStore(active: [clientRec1])
            let serverStore = InMemoryPairingStore(active: [serverRec1])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

            let listenerFactory = MockTransportListenerFactory()
            let offerExpBox = LockedBox<XCTestExpectation?>(nil)
            let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID, revision: UUID)?>(nil)

            let listener = SignalingListener(
                codec: CoreServerSignalingCodec(executor: executor),
                identityProvider: StubIdentityProvider(
                    defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
                ),
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
                ]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, rev, session, _, _ in
                        heldOffer.withLock { $0 = (linkID, ticket, session, rev) }
                        offerExpBox.value?.fulfill()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]

            let client = SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
                    mockListener.accept(pair.server)
                    return pair.client
                },
                clock: clock
            )

            // Open Offer #1
            let exp1 = expectation(description: "offer 1 held")
            offerExpBox.withLock { $0 = exp1 }
            let session1 = UUID()
            guard case .success(let ch1) = await client.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec1, store: clientStore, clock: clock)
            ) else {
                XCTFail("Expected openSession 1")
                await listener.stop()
                return
            }
            let neg1Task = Task { await ch1.negotiate(session: session1, offerSDP: Data("v=0\r\ns=1\r\n".utf8)) }
            await fulfillment(of: [exp1], timeout: 10.0)
            let held1 = try XCTUnwrap(heldOffer.value)

            // Wrong linkID and wrong session MUST fail closed without running commit closure or consuming ticket!
            let badCommitCalled = LockedBox<Bool>(false)
            let wrongLinkRes = await listener.commitAnswer(
                linkID: UUID(),
                ticket: held1.ticket,
                session: held1.session,
                sdp: Data("v=0\r\ns=ans\r\n".utf8)
            ) { _ in
                badCommitCalled.withLock { $0 = true }
                return .commit
            }
            if case .failure(let err) = wrongLinkRes {
                XCTAssertEqual(err, .malformed)
            } else {
                XCTFail("Expected wrong linkID commitAnswer to fail with .malformed")
            }
            let wrongSessionRes = await listener.commitAnswer(
                linkID: held1.linkID,
                ticket: held1.ticket,
                session: UUID(),
                sdp: Data("v=0\r\ns=ans\r\n".utf8)
            ) { _ in
                badCommitCalled.withLock { $0 = true }
                return .commit
            }
            if case .failure(let err) = wrongSessionRes {
                XCTAssertEqual(err, .malformed)
            } else {
                XCTFail("Expected wrong session commitAnswer to fail with .malformed")
            }
            XCTAssertFalse(badCommitCalled.value)

            // Valid identities: commit closure receives full AnswerCommitContext and refuses with .busy!
            let seenContext = LockedBox<AnswerCommitContext?>(nil)
            let refuseRes = await listener.commitAnswer(
                linkID: held1.linkID,
                ticket: held1.ticket,
                session: held1.session,
                sdp: Data("v=0\r\ns=ans\r\n".utf8)
            ) { ctx in
                seenContext.withLock { $0 = ctx }
                return .refuse(reply: .busy, failure: .busy)
            }
            if case .failure(let err) = refuseRes {
                XCTAssertEqual(err, .busy)
            } else {
                XCTFail("Expected refused commitAnswer to return .failure(.busy)")
            }
            let ctx = try XCTUnwrap(seenContext.value)
            XCTAssertEqual(ctx.linkID, held1.linkID)
            XCTAssertEqual(ctx.ticket, held1.ticket)
            XCTAssertEqual(ctx.session, session1)
            XCTAssertEqual(ctx.revision, rev1)
            XCTAssertEqual(ctx.boundary, serverBoundary)
            let neg1Outcome = await neg1Task.value
            XCTAssertEqual(neg1Outcome, .failure(.busy))

            await listener.stop()
        }

        // Subcase D: Receiver commit closure + synchronous Answer enqueue run inside the EXACT SAME
        // serialized credential-executor step BEFORE a queued forgetCredential(revision:) can run!
        do {
            let rev1 = UUID()
            let key1 = Data(repeating: 0x41, count: 32)
            let serverRec1 = PeerRecord(id: idI, revision: rev1, name: "iPad", key: key1, endpoint: nil)!
            let clientRec1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: endpoint.canonicalString)!
            let clientStore = InMemoryPairingStore(active: [clientRec1])
            let serverStore = InMemoryPairingStore(active: [serverRec1])

            let events = LockedBox<[String]>([])
            let forgotExp = expectation(description: "queued forgetCredential completed after atomic Answer enqueue")
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                callbacks: CoreServerCallbacks(
                    onForgot: { _, _, _ in
                        events.withLock { $0.append("forgot") }
                        forgotExp.fulfill()
                    }
                )
            )

            let listenerFactory = MockTransportListenerFactory()
            let offerExp = expectation(description: "offer held for atomicity check")
            let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)

            let listener = SignalingListener(
                codec: CoreServerSignalingCodec(executor: executor),
                identityProvider: StubIdentityProvider(
                    defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
                ),
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
                ]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        heldOffer.withLock { $0 = (linkID, ticket, session) }
                        offerExp.fulfill()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]

            let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            pair.server.setOnEnqueueHook { frame in
                if frame.rawType == FrameType.answer.rawValue {
                    events.withLock { $0.append("answerEnqueued") }
                }
            }
            let client = SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(pair.server)
                    return pair.client
                },
                clock: clock
            )

            let session = UUID()
            guard case .success(let ch) = await client.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec1, store: clientStore, clock: clock)
            ) else {
                XCTFail("Expected openSession")
                await listener.stop()
                return
            }
            let negTask = Task { await ch.negotiate(session: session, offerSDP: Data("v=0\r\ns=atomic\r\n".utf8)) }
            await fulfillment(of: [offerExp], timeout: 10.0)

            let held = try XCTUnwrap(heldOffer.value)
            let answerSDP = Data("v=0\r\ns=atomic-answer\r\n".utf8)
            let commitRes = await listener.commitAnswer(
                linkID: held.linkID,
                ticket: held.ticket,
                session: held.session,
                sdp: answerSDP
            ) { _ in
                events.withLock { $0.append("receiverCommit") }
                // Queue a credential revocation on the SAME executor while commitAnswer is still executing!
                Task {
                    _ = try? await executor.revokeDevice(revision: rev1)
                }
                return .commit
            }
            await fulfillment(of: [forgotExp], timeout: 10.0)

            if case .failure(let err) = commitRes {
                XCTFail("Expected atomic commitAnswer to succeed, got \(err)")
            }
            let negOutcome = await negTask.value
            XCTAssertEqual(negOutcome, .success(answerSDP))
            XCTAssertEqual(
                events.value,
                ["receiverCommit", "answerEnqueued", "forgot"],
                "Answer MUST be enqueued inside the same serialized step as Receiver commit, before queued forget runs"
            )
            await listener.stop()
        }

        // Subcase E: forgetCredential(revision:) immediately invalidates a held Offer ticket for that revision,
        // sends RejectPlain(1) to the peer, fires onTicketCancelled, and refuses subsequent commitAnswer!
        do {
            let rev1 = UUID()
            let key1 = Data(repeating: 0x51, count: 32)
            let serverRec1 = PeerRecord(id: idI, revision: rev1, name: "iPad", key: key1, endpoint: nil)!
            let clientRec1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: endpoint.canonicalString)!
            let clientStore = InMemoryPairingStore(active: [clientRec1])
            let serverStore = InMemoryPairingStore(active: [serverRec1])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

            let listenerFactory = MockTransportListenerFactory()
            let offerExp = expectation(description: "offer held before forget")
            let cancelExp = expectation(description: "ticket cancelled on forget")
            let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)

            let listener = SignalingListener(
                codec: CoreServerSignalingCodec(executor: executor),
                identityProvider: StubIdentityProvider(
                    defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
                ),
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
                ]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        heldOffer.withLock { $0 = (linkID, ticket, session) }
                        offerExp.fulfill()
                    },
                    onTicketCancelled: { _, ticket in
                        if ticket == heldOffer.value?.ticket {
                            cancelExp.fulfill()
                        }
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]

            let client = SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
                    mockListener.accept(pair.server)
                    return pair.client
                },
                clock: clock
            )

            guard case .success(let ch) = await client.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec1, store: clientStore, clock: clock)
            ) else {
                XCTFail("Expected openSession")
                await listener.stop()
                return
            }
            let negTask = Task { await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=forget\r\n".utf8)) }
            await fulfillment(of: [offerExp], timeout: 10.0)

            _ = try await executor.revokeDevice(revision: rev1)
            await fulfillment(of: [cancelExp], timeout: 10.0)

            let negOutcome = await negTask.value
            XCTAssertEqual(negOutcome, .failure(.notRecognised))

            let held = try XCTUnwrap(heldOffer.value)
            let commitCalled = LockedBox<Bool>(false)
            let commitRes = await listener.commitAnswer(
                linkID: held.linkID,
                ticket: held.ticket,
                session: held.session,
                sdp: Data("v=0\r\ns=late\r\n".utf8)
            ) { _ in
                commitCalled.withLock { $0 = true }
                return .commit
            }
            XCTAssertFalse(commitCalled.value)
            if case .failure(let err) = commitRes {
                XCTAssertEqual(err, .notRecognised)
            } else {
                XCTFail("Expected commitAnswer after forgetCredential to return .failure(.notRecognised)")
            }
            await listener.stop()
        }
    }

    // MARK: - 5. Wrong Code Five Times (Per-Source Ignore + Other Source Still Allowed)

    func testEndToEndWrongCodeFiveTimesIgnoresSourceAndAllowsOtherSource() async throws {
        let clock = ContinuousSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let goodCode = try PairingCode.parse("0123-4567-89AB")
        let wrongCode = try PairingCode.parse("ZZZZ-ZZZZ-ZZZZ")

        let serverStore = InMemoryPairingStore()
        let promotedExp = expectation(description: "other source paired with good code")
        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(onPromoted: { _, _ in promotedExp.fulfill() })
        )
        _ = try await executor.issuePairingCode(explicitCode: goodCode)

        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP, otherClientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock
        )
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        func makeClient(ip: String, index: UInt32) -> SignalingClient {
            SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: index, address: ip),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    let pair = LoopbackConnectionPair(
                        clientBoundary: LinkBoundary(local: ip, remote: Self.serverIP, index: index),
                        serverBoundary: LinkBoundary(local: Self.serverIP, remote: ip, index: 11)
                    )
                    mockListener.accept(pair.server)
                    return pair.client
                },
                clock: clock
            )
        }

        let badClient = makeClient(ip: clientIP, index: 12)
        for attempt in 1...5 {
            let res = await badClient.pair(
                host: serverIP,
                port: port,
                codec: CoreClientPairingCodec(
                    localID: idI,
                    localName: "iPad",
                    endpoint: endpoint,
                    code: wrongCode,
                    store: InMemoryPairingStore(),
                    clock: clock
                )
            )
            XCTAssertEqual(res, .failed(.rejected(.failed)), "Wrong code attempt \(attempt) must return PairReject(.failed)")
        }

        let ignored = await executor.isPairingSourceIgnored(clientIP)
        let failCount = await executor.pairingFailureCount(forSource: clientIP)
        XCTAssertTrue(ignored, "Source must be ignored after 5 wrong-code attempts")
        XCTAssertEqual(failCount, 5)

        // Verify malformed PairConfirmI from another source ALSO increments failure accounting without consuming code.
        let malformedPair = LoopbackConnectionPair(
            clientBoundary: LinkBoundary(local: otherClientIP, remote: serverIP, index: 13),
            serverBoundary: LinkBoundary(local: serverIP, remote: otherClientIP, index: 11)
        )
        mockListener.accept(malformedPair.server)
        var probeInit = PairingInitiator(
            localID: idI,
            localName: "iPad-Malformed",
            endpoint: endpoint,
            code: goodCode,
            store: InMemoryPairingStore()
        )
        guard case .sendFrame(let initBytes, _) = probeInit.start(nowMs: clock.nowMs()),
              let initFrame = try? FrameCodec.decodeSingle(initBytes)
        else {
            XCTFail("Expected PairInit")
            await listener.stop()
            return
        }
        _ = await malformedPair.client.writeFrame(initFrame, isFinal: false, timeoutMs: 10_000)
        guard case .success = await malformedPair.client.readFrame(timeoutMs: 10_000) else {
            XCTFail("Expected PairResp before malformed PairConfirmI")
            await listener.stop()
            return
        }
        // Send truncated 4-byte PairConfirmI (must be 32 bytes) -> server closes silently & counts 1 failure!
        _ = await malformedPair.client.writeFrame(WireFrame(type: .pairConfirmI, body: Data([1, 2, 3, 4])), isFinal: false, timeoutMs: 10_000)
        let afterMalformed = await malformedPair.client.readFrame(timeoutMs: 10_000)
        XCTAssertEqual(afterMalformed, .failure(.cancelled))
        let countedMalformed = await Self.waitUntil(timeoutSeconds: 10.0) {
            await executor.pairingFailureCount(forSource: otherClientIP) == 1
        }
        XCTAssertTrue(countedMalformed, "Malformed PairConfirmI must count as 1 failed initiator proof")
        let otherFailCount = await executor.pairingFailureCount(forSource: otherClientIP)
        XCTAssertEqual(otherFailCount, 1, "Malformed PairConfirmI must count as 1 failed initiator proof")

        // 6th attempt from the SAME ignored source — even with the GOOD code — is silently closed!
        let sixthRes = await badClient.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(
                localID: idI,
                localName: "iPad",
                endpoint: endpoint,
                code: goodCode,
                store: InMemoryPairingStore(),
                clock: clock
            )
        )
        XCTAssertEqual(sixthRes, .failed(.cancelled), "Ignored source must be silently closed on 6th attempt")

        // A DIFFERENT source using the GOOD code must STILL succeed!
        let goodClient = makeClient(ip: otherClientIP, index: 13)
        let otherStore = InMemoryPairingStore()
        let goodRes = await goodClient.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(
                localID: idI,
                localName: "iPad-Other",
                endpoint: endpoint,
                code: goodCode,
                store: otherStore,
                clock: clock
            )
        )
        guard case .completed = goodRes else {
            XCTFail("Expected non-ignored source to succeed with good code, got \(goodRes)")
            await listener.stop()
            return
        }
        await fulfillment(of: [promotedExp], timeout: 10.0)

        await listener.stop()
    }

    // MARK: - 6. Code Cancelled During a Frame Wait

    func testEndToEndCodeCancelledDuringFrameWaitClosesLiveExchangeImmediately() async throws {
        // Driven on VirtualSignalingClock so code cancellation proves immediate live exchange closure
        // at unchanged virtual time (zero real-time upper bound race).
        let clock = VirtualSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let code = try PairingCode.parse("7777-8888-9999")
        let serverStore = InMemoryPairingStore()
        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
        _ = try await executor.issuePairingCode(explicitCode: code)

        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock
        )
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary, clock: clock)
        mockListener.accept(pair.server)

        // Wrap CoreClientPairingCodec so the client pauses right after receiving PairResp
        // (leaving the server inside its 5-second FrameWait for PairConfirmI!).
        let coreCodec = CoreClientPairingCodec(
            localID: idI,
            localName: "iPad",
            endpoint: endpoint,
            code: code,
            store: InMemoryPairingStore(),
            clock: clock
        )
        let clientGate = TestPauseGate()

        let pausingCodec = PausingClientPairingCodec(inner: coreCodec) {
            await clientGate.pause()
        }

        let client = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in pair.client },
            clock: clock
        )

        let targetHost = serverIP
        let targetPort = port
        let pairTask = Task<PairingClientResult, Never> {
            await client.pair(host: targetHost, port: targetPort, codec: pausingCodec)
        }
        await clientGate.waitUntilEntered()

        // Cancel the code on the Mac while the server is in its 5 s FrameWait for PairConfirmI!
        let cancelStartMs = clock.nowMs()
        await executor.cancelPairingCode()
        let closedImmediately = await Self.waitUntil(timeoutSeconds: 15.0) { pair.server.isClosedSnapshot }
        XCTAssertTrue(closedImmediately, "Server connection must close immediately on code cancellation")
        XCTAssertEqual(clock.nowMs(), cancelStartMs, "Must close immediately without advancing toward 5 s frame timeout")

        // Release client to attempt sending PairConfirmI -> fails with .cancelled!
        clientGate.release()
        let pairResult = await pairTask.value
        XCTAssertEqual(pairResult, .failed(.cancelled))

        await listener.stop()
    }

    // MARK: - 7. Peer Removed from Tailnet Between Peer Check and Offer

    func testEndToEndPeerRemovedFromTailnetBetweenCheckAndOffer() async throws {
        let clock = ContinuousSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let code = try PairingCode.parse("3333-4444-5555")
        let clientStore = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore()
        let promotedExp = expectation(description: "paired")

        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(onPromoted: { _, _ in promotedExp.fulfill() })
        )
        _ = try await executor.issuePairingCode(explicitCode: code)

        let identityProvider = StubIdentityProvider(
            defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
        )
        let listenerFactory = MockTransportListenerFactory()
        let offerDispatched = LockedBox<Bool>(false)

        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: identityProvider,
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, _, _, _, _, _, _ in
                    offerDispatched.withLock { $0 = true }
                }
            )
        )
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let client = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
                mockListener.accept(pair.server)
                return pair.client
            },
            clock: clock
        )

        // 1. Pair cleanly while peer is on the tailnet.
        let pairRes = await client.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: clientStore, clock: clock)
        )
        guard case .completed = pairRes else {
            XCTFail("Expected pairing success, got \(pairRes)")
            await listener.stop()
            return
        }
        await fulfillment(of: [promotedExp], timeout: 10.0)

        // 2. Peer passes initial allowlist check and completes Hello -> Challenge!
        let pinnedPeer = try XCTUnwrap(try clientStore.load().active.first)
        guard case .success(let channel) = await client.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: pinnedPeer, store: clientStore, clock: clock)
        ) else {
            XCTFail("Expected openSession to succeed before tailnet removal")
            await listener.stop()
            return
        }

        // 3. Peer is REMOVED from the tailnet BEFORE sending Offer!
        await identityProvider.setDefault(
            .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [otherClientIP])!)
        )
        _ = await listener.reconcile(token: 2, port: port)

        // 4. Client submits Offer -> must fail cleanly and NEVER produce an onOffer event!
        let negRes = await channel.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=blocked\r\n".utf8))
        if case .success = negRes {
            XCTFail("Offer from peer removed from tailnet must never succeed")
        }
        let drainedRemoved = await Self.waitUntil(timeoutSeconds: 10.0) {
            await listener.pendingConnectionCount == 0
        }
        XCTAssertTrue(drainedRemoved, "Removed peer connection must finish draining")
        XCTAssertFalse(offerDispatched.value, "Removed tailnet peer must never reach onOffer dispatch")

        await listener.stop()
    }

    // MARK: - 7b. Peer Eviction Prevents Already-Queued PairConfirmI, PairDone, and Offer Mutations

    func testEvictionPreventsQueuedPairConfirmIPairDoneAndOfferMutations() async throws {
        let clock = ContinuousSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)

        // Helper wiring a real CoreCredentialExecutor + SignalingListener with a hook that pauses
        // an already-dispatched frame call AFTER listener checks pass, allowing eviction to run first.
        func makeRig(
            serverStore: InMemoryPairingStore,
            pauseFrameType: UInt8,
            onOfferDispatched: (@Sendable () -> Void)? = nil
        ) async -> (
            executor: CoreCredentialExecutor,
            identityProvider: StubIdentityProvider,
            listener: SignalingListener,
            mockListener: MockTransportListener,
            pausedExp: XCTestExpectation,
            completedExp: XCTestExpectation,
            release: @Sendable () -> Void
        ) {
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock
            )
            let identityProvider = StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP, otherClientIP])!)
            )
            let listenerFactory = MockTransportListenerFactory()
            let pausedExp = expectation(description: "frame 0x\(String(pauseFrameType, radix: 16)) queued before executor")
            let completedExp = expectation(description: "frame 0x\(String(pauseFrameType, radix: 16)) finished executor call")
            let pauseGate = TestPauseGate()

            let hookCodec = PausingFrameCoreServerCodec(
                inner: CoreServerSignalingCodec(executor: executor),
                pauseFrameType: pauseFrameType,
                onPaused: {
                    await pauseGate.pause { pausedExp.fulfill() }
                },
                onCompleted: {
                    completedExp.fulfill()
                }
            )
            let listener = SignalingListener(
                codec: hookCodec,
                identityProvider: identityProvider,
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
                ]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { _, _, _, _, _, _, _ in
                        onOfferDispatched?()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]
            let release: @Sendable () -> Void = {
                pauseGate.release()
            }
            return (executor, identityProvider, listener, mockListener, pausedExp, completedExp, release)
        }

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)

        // Subcase 1: Queued PairConfirmI MUST NOT consume active code or stage pending credential after peer eviction.
        do {
            let serverStore = InMemoryPairingStore()
            let code = try PairingCode.parse("1111-2222-3333")
            let rig = await makeRig(serverStore: serverStore, pauseFrameType: FrameType.pairConfirmI.rawValue)
            _ = try await rig.executor.issuePairingCode(explicitCode: code)

            let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            rig.mockListener.accept(pair.server)

            var initiator = PairingInitiator(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: InMemoryPairingStore())
            guard case .sendFrame(let initBytes, _) = initiator.start(nowMs: clock.nowMs()),
                  let initFrame = try? FrameCodec.decodeSingle(initBytes)
            else {
                XCTFail("Expected PairInit")
                await rig.listener.stop()
                return
            }
            _ = await pair.client.writeFrame(initFrame, isFinal: false, timeoutMs: 10_000)
            guard case .success(let respFrame) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .sendFrame(let confirmIBytes, _) = initiator.receive(respFrame, nowMs: clock.nowMs()),
                  let confirmIFrame = try? FrameCodec.decodeSingle(confirmIBytes)
            else {
                XCTFail("Expected PairResp and PairConfirmI")
                await rig.listener.stop()
                return
            }
            // Send valid PairConfirmI; pauses right after listener check before hitting executor.
            _ = await pair.client.writeFrame(confirmIFrame, isFinal: false, timeoutMs: 10_000)
            await fulfillment(of: [rig.pausedExp], timeout: 10.0)

            // Evict clientIP from tailnet membership!
            await rig.identityProvider.setDefault(
                .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [otherClientIP])!)
            )
            _ = await rig.listener.reconcile(token: 2, port: port)

            // Release the already-queued PairConfirmI executor call and await its completion deterministically.
            rig.release()
            await fulfillment(of: [rig.completedExp], timeout: 10.0)

            let hasCodeAfter = await rig.executor.hasActivePairingCode
            let activeExAfter = await rig.executor.activePairingExchangeID
            let loadedAfter = try serverStore.load()
            XCTAssertTrue(hasCodeAfter, "Evicted peer's queued PairConfirmI must NOT consume the active pairing code")
            XCTAssertNil(activeExAfter, "Eviction must release the evicted peer's pairing exchange slot")
            XCTAssertNil(loadedAfter.pending, "Evicted peer's queued PairConfirmI must NOT stage a pending credential")
            await rig.listener.stop()
        }

        // Subcase 2: Queued PairDone MUST NOT promote staged pending credential after peer eviction.
        do {
            let oldRev = UUID()
            let oldRec = PeerRecord(id: idI, revision: oldRev, name: "iPad-Old", key: Data(repeating: 0x11, count: 32), endpoint: nil)!
            let serverStore = InMemoryPairingStore(active: [oldRec])
            let code = try PairingCode.parse("2222-3333-4444")
            let rig = await makeRig(serverStore: serverStore, pauseFrameType: FrameType.pairDone.rawValue)
            _ = try await rig.executor.issuePairingCode(explicitCode: code)

            let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            rig.mockListener.accept(pair.server)

            var initiator = PairingInitiator(localID: idI, localName: "iPad-New", endpoint: endpoint, code: code, store: InMemoryPairingStore())
            guard case .sendFrame(let initBytes, _) = initiator.start(nowMs: clock.nowMs()),
                  let initFrame = try? FrameCodec.decodeSingle(initBytes)
            else {
                XCTFail("Expected PairInit")
                await rig.listener.stop()
                return
            }
            _ = await pair.client.writeFrame(initFrame, isFinal: false, timeoutMs: 10_000)
            guard case .success(let respFrame) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .sendFrame(let confirmIBytes, _) = initiator.receive(respFrame, nowMs: clock.nowMs()),
                  let confirmIFrame = try? FrameCodec.decodeSingle(confirmIBytes)
            else {
                XCTFail("Expected PairResp")
                await rig.listener.stop()
                return
            }
            _ = await pair.client.writeFrame(confirmIFrame, isFinal: false, timeoutMs: 10_000)
            guard case .success(let confirmRFrame) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .completed(_, let doneBytes) = initiator.receive(confirmRFrame, nowMs: clock.nowMs()),
                  let doneFrame = try? FrameCodec.decodeSingle(doneBytes)
            else {
                XCTFail("Expected PairConfirmR and PairDone")
                await rig.listener.stop()
                return
            }
            let stagedBefore = try XCTUnwrap(try serverStore.load().pending)

            // Send valid PairDone; pauses right after listener check before hitting executor.
            _ = await pair.client.writeFrame(doneFrame, isFinal: true, timeoutMs: 10_000)
            await fulfillment(of: [rig.pausedExp], timeout: 10.0)

            // Evict clientIP from tailnet membership!
            await rig.identityProvider.setDefault(
                .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [otherClientIP])!)
            )
            _ = await rig.listener.reconcile(token: 2, port: port)

            // Release the already-queued PairDone executor call and await its completion deterministically.
            rig.release()
            await fulfillment(of: [rig.completedExp], timeout: 10.0)

            let loadedAfter = try serverStore.load()
            XCTAssertEqual(loadedAfter.active.map(\.revision), [oldRev], "Evicted peer's queued PairDone must NOT promote pending credential")
            XCTAssertEqual(loadedAfter.pending?.revision, stagedBefore.revision, "Pending credential must remain unpromoted")
            await rig.listener.stop()
        }

        // Subcase 3: Queued Offer under a pending credential MUST NOT promote pending or emit onOffer after peer eviction.
        do {
            let oldRev = UUID()
            let pendingRev = UUID()
            let oldRec = PeerRecord(id: idI, revision: oldRev, name: "iPad-Old", key: Data(repeating: 0x11, count: 32), endpoint: nil)!
            let pendingKey = Data(repeating: 0x22, count: 32)
            let pendingServerRec = PeerRecord(id: idI, revision: pendingRev, name: "iPad-Pending", key: pendingKey, endpoint: nil)!
            let pendingClientRec = PeerRecord(id: idR, revision: pendingRev, name: "Mac", key: pendingKey, endpoint: endpoint.canonicalString)!
            let serverStore = InMemoryPairingStore(
                active: [oldRec],
                pending: pendingServerRec,
                expiry: Date().addingTimeInterval(600)
            )
            let offerDispatched = LockedBox<Bool>(false)
            let rig = await makeRig(
                serverStore: serverStore,
                pauseFrameType: FrameType.offer.rawValue,
                onOfferDispatched: { offerDispatched.withLock { $0 = true } }
            )

            let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            rig.mockListener.accept(pair.server)

            var sessionInit = SessionInitiator(localID: idI, pinnedPeer: pendingClientRec)
            guard case .sendHello(let helloBytes, _) = try sessionInit.start(nowMs: clock.nowMs()),
                  let helloFrame = try? FrameCodec.decodeSingle(helloBytes)
            else {
                XCTFail("Expected Hello")
                await rig.listener.stop()
                return
            }
            _ = await pair.client.writeFrame(helloFrame, isFinal: false, timeoutMs: 10_000)
            guard case .success(let chFrame) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .readyForOffer = sessionInit.receiveChallenge(chFrame, nowMs: clock.nowMs()),
                  case .sendOffer(let offerBytes, _) = sessionInit.buildOffer(session: UUID(), sdp: Data("v=0\r\ns=evicted\r\n".utf8), nowMs: clock.nowMs()),
                  let offerFrame = try? FrameCodec.decodeSingle(offerBytes)
            else {
                XCTFail("Expected Challenge and Offer")
                await rig.listener.stop()
                return
            }

            // Send valid pending-key Offer; pauses right after listener check before hitting executor.
            _ = await pair.client.writeFrame(offerFrame, isFinal: false, timeoutMs: 10_000)
            await fulfillment(of: [rig.pausedExp], timeout: 10.0)

            // Evict clientIP from tailnet membership!
            await rig.identityProvider.setDefault(
                .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [otherClientIP])!)
            )
            _ = await rig.listener.reconcile(token: 2, port: port)

            // Release the already-queued Offer executor call and await its completion deterministically.
            rig.release()
            await fulfillment(of: [rig.completedExp], timeout: 10.0)

            let loadedAfter = try serverStore.load()
            XCTAssertEqual(loadedAfter.active.map(\.revision), [oldRev], "Evicted peer's queued Offer must NOT promote pending credential")
            XCTAssertEqual(loadedAfter.pending?.revision, pendingRev, "Pending credential must remain unpromoted")
            XCTAssertFalse(offerDispatched.value, "Evicted peer's queued Offer must never dispatch onOffer")
            await rig.listener.stop()
        }

        // Subcase 4: Listener stop() MUST also refuse an already-queued PairConfirmI before Core mutates code/store.
        do {
            let serverStore = InMemoryPairingStore()
            let code = try PairingCode.parse("3333-4444-5555")
            let rig = await makeRig(serverStore: serverStore, pauseFrameType: FrameType.pairConfirmI.rawValue)
            _ = try await rig.executor.issuePairingCode(explicitCode: code)

            let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            rig.mockListener.accept(pair.server)

            var initiator = PairingInitiator(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: InMemoryPairingStore())
            guard case .sendFrame(let initBytes, _) = initiator.start(nowMs: clock.nowMs()),
                  let initFrame = try? FrameCodec.decodeSingle(initBytes)
            else {
                XCTFail("Expected PairInit")
                await rig.listener.stop()
                return
            }
            _ = await pair.client.writeFrame(initFrame, isFinal: false, timeoutMs: 10_000)
            guard case .success(let respFrame) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .sendFrame(let confirmIBytes, _) = initiator.receive(respFrame, nowMs: clock.nowMs()),
                  let confirmIFrame = try? FrameCodec.decodeSingle(confirmIBytes)
            else {
                XCTFail("Expected PairResp and PairConfirmI")
                await rig.listener.stop()
                return
            }
            _ = await pair.client.writeFrame(confirmIFrame, isFinal: false, timeoutMs: 10_000)
            await fulfillment(of: [rig.pausedExp], timeout: 10.0)

            // Stop the listener while PairConfirmI is queued!
            await rig.listener.stop()

            rig.release()
            await fulfillment(of: [rig.completedExp], timeout: 10.0)

            let hasCodeAfter = await rig.executor.hasActivePairingCode
            let loadedAfter = try serverStore.load()
            XCTAssertTrue(hasCodeAfter, "Queued PairConfirmI after stop() must NOT consume the pairing code")
            XCTAssertNil(loadedAfter.pending, "Queued PairConfirmI after stop() must NOT stage a pending credential")
        }
    }

    // MARK: - 7b. Pending Expiry Restore on Init, Backwards Clock Reschedule, and Storage Failure Retry

    func testPendingExpiryRestoresOnInitReschedulesBackwardsClockAndRetriesStorageFailure() async throws {
        let clock = ContinuousSignalingClock()
        let key = Data(repeating: 0x62, count: 32)
        let activeRev = UUID()
        let activeRec = PeerRecord(id: idI, revision: activeRev, name: "iPad-Old", key: Data(repeating: 0x11, count: 32), endpoint: nil)!

        // Subcase A: Reconstructed CoreCredentialExecutor restores a persisted pending credential from store
        // during init and fires its expiry timer automatically without any external method call.
        // Uses an injected wallClock so a scheduling pause before init cannot purge the pending entry prematurely.
        do {
            let pendingRev = UUID()
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "iPad-Pending", key: key, endpoint: nil)!
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let wallNow = LockedBox<Date>(base)
            let wallClockCalls = LockedBox<Int>(0)
            let expiry = base.addingTimeInterval(0.08)
            let store = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiry,
                now: { wallNow.value }
            )
            let expiredExp = expectation(description: "restored pending credential expired automatically")
            let expiredRev = LockedBox<UUID?>(nil)
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: store,
                clock: clock,
                wallClock: {
                    wallClockCalls.withLock { $0 += 1 }
                    return wallNow.value
                },
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        expiredRev.withLock { $0 = rev }
                        expiredExp.fulfill()
                    }
                )
            )
            let armed = await Self.waitUntil(timeoutSeconds: 15.0) { wallClockCalls.value >= 1 }
            XCTAssertTrue(armed, "Restored pending expiry timer must arm during init")
            wallNow.withLock { $0 = expiry.addingTimeInterval(0.05) }
            await fulfillment(of: [expiredExp], timeout: 15.0)
            XCTAssertEqual(expiredRev.value, pendingRev)
            let loaded = try store.load()
            XCTAssertNil(loaded.pending, "Expired persisted pending credential must be purged")
            XCTAssertEqual(loaded.active.map(\.revision), [activeRev], "Active credential must remain untouched")
            _ = await executor.hasActivePairingCode
        }

        // Subcase B: Early wake / backwards wall clock keeps pending tracked and reschedules until real expiry.
        do {
            let pendingRev = UUID()
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "iPad-Backwards", key: key, endpoint: nil)!
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let wallNow = LockedBox<Date>(base)
            let wallClockCalls = LockedBox<Int>(0)
            let expiry = base.addingTimeInterval(0.06)
            let store = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiry,
                now: { wallNow.value }
            )
            let expiredExp = expectation(description: "pending expired after backwards wall clock moved forward again")
            let expiredCount = LockedBox<Int>(0)
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: store,
                clock: clock,
                wallClock: {
                    // Return `base` on call #1 (arming the 60 ms timer) and immediately step backwards so call #2
                    // is deterministically guaranteed to observe the backwards clock even under thread pauses.
                    let callNum = wallClockCalls.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if callNum == 1 {
                        wallNow.withLock { $0 = base.addingTimeInterval(-0.08) }
                        return base
                    }
                    return wallNow.value
                },
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        XCTAssertEqual(rev, pendingRev)
                        expiredCount.withLock { $0 += 1 }
                        expiredExp.fulfill()
                    }
                )
            )

            // Wait deterministically for the initial timer to wake early (call #2 in expirePendingIfMatches)
            // and reschedule (call #3 in armPendingExpiryTimer) without dropping tracking or expiring!
            let rescheduled = await Self.waitUntil(timeoutSeconds: 15.0) { wallClockCalls.value >= 3 }
            XCTAssertTrue(rescheduled, "Early wake under backwards wall clock must wake and reschedule")
            XCTAssertEqual(expiredCount.value, 0, "Early wake under backwards wall clock must not expire pending prematurely")
            XCTAssertEqual(try store.load().pending?.revision, pendingRev)

            // Now advance wall clock past expiry -> rescheduled timer fires automatically and expires pending!
            wallNow.withLock { $0 = expiry.addingTimeInterval(0.05) }
            await fulfillment(of: [expiredExp], timeout: 15.0)
            XCTAssertEqual(expiredCount.value, 1)
            XCTAssertNil(try store.load().pending)
            _ = await executor.hasActivePairingCode
        }

        // Subcase C: Storage failure during expiry emits onStorageFailed, retains tracking, and retries
        // once storage recovers (both via automatic retry timer and via tickPairing()).
        do {
            let pendingRev = UUID()
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "iPad-StorageFail", key: key, endpoint: nil)!
            let base = Date(timeIntervalSince1970: 1_700_001_000)
            let wallNow = LockedBox<Date>(base)
            let expiry = base.addingTimeInterval(0.05)
            let store = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiry,
                now: { wallNow.value }
            )
            let storageFailExp = expectation(description: "storage failure reported on pending expiry")
            let storageFailFulfilled = LockedBox<Bool>(false)
            let expiredExp = expectation(description: "pending expired after storage recovered")

            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: store,
                clock: clock,
                wallClock: { wallNow.value },
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        XCTAssertEqual(rev, pendingRev)
                        expiredExp.fulfill()
                    },
                    onStorageFailed: { _ in
                        let shouldFulfill = storageFailFulfilled.withLock { done -> Bool in
                            if done { return false }
                            done = true
                            return true
                        }
                        if shouldFulfill { storageFailExp.fulfill() }
                    }
                )
            )

            // Inject storage failure and advance wall clock past expiry BEFORE the timer fires!
            store.setLoadFailure(.storageFailure("keychain unavailable"))
            wallNow.withLock { $0 = expiry.addingTimeInterval(0.10) }
            await fulfillment(of: [storageFailExp], timeout: 10.0)

            // Recover storage -> subsequent tickPairing() MUST still track & expire it!
            store.setLoadFailure(nil)
            await executor.tickPairing()
            await fulfillment(of: [expiredExp], timeout: 10.0)
            XCTAssertNil(try store.load().pending)
        }

        // Subcase D: Automatic retry timer after storage failure (without manual tickPairing) AND
        // automatic restore retry after storage failure during init!
        do {
            let pendingRev = UUID()
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "iPad-AutoRetry", key: key, endpoint: nil)!
            let base = Date(timeIntervalSince1970: 1_700_002_000)
            let wallNow = LockedBox<Date>(base)
            let expiry = base.addingTimeInterval(0.05)
            let store = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiry,
                now: { wallNow.value }
            )
            // Fail load even during init()!
            store.setLoadFailure(.storageFailure("keychain locked at launch"))

            let initFailExp = expectation(description: "init storage failure reported")
            let initFailFulfilled = LockedBox<Bool>(false)
            let restoredExp = expectation(description: "automatic retry restored pending from store")
            let restoredFulfilled = LockedBox<Bool>(false)
            let expiredExp = expectation(description: "pending restored and expired automatically after retry")

            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: store,
                clock: clock,
                wallClock: { wallNow.value },
                pendingExpiryRetryDelayMs: 30,
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        XCTAssertEqual(rev, pendingRev)
                        expiredExp.fulfill()
                    },
                    onCredentialChanged: { rev, _ in
                        if rev == activeRev {
                            let should = restoredFulfilled.withLock { done -> Bool in
                                if done { return false }
                                done = true
                                return true
                            }
                            if should { restoredExp.fulfill() }
                        }
                    },
                    onStorageFailed: { _ in
                        let should = initFailFulfilled.withLock { done -> Bool in
                            if done { return false }
                            done = true
                            return true
                        }
                        if should { initFailExp.fulfill() }
                    }
                )
            )

            await fulfillment(of: [initFailExp], timeout: 10.0)

            // Unlock storage while wallNow is still before expiry, and wait deterministically for
            // the automatic retry timer to run `restorePendingFromStoreIfNeeded()` (which arms the
            // pending expiry timer and publishes `onCredentialChanged` without any `tickPairing()`).
            store.setLoadFailure(nil)
            await fulfillment(of: [restoredExp], timeout: 10.0)
            // Advance wall clock past expiry -> armed timer fires automatically without calling tickPairing()!
            wallNow.withLock { $0 = expiry.addingTimeInterval(0.05) }
            await fulfillment(of: [expiredExp], timeout: 10.0)
            XCTAssertNil(try store.load().pending)
            _ = await executor.hasActivePairingCode
        }
    }

    /// Product regression: if a pending credential is ALREADY tracked by `CoreCredentialExecutor`
    /// (e.g. staged during a live Mac pairing window), and `syncAuthoritativeCredential()` or
    /// `restorePendingFromStoreIfNeeded()` runs `store.load()` AFTER the wall clock has passed
    /// expiry (causing `store.load()` to purge the pending entry), `onPendingExpired` MUST still
    /// fire exactly once so `MacPairingCoordinator` does not stay stuck on `.pendingConfirmation`.
    func testTrackedPendingExpiryFiresOnPendingExpiredWhenPurgedDuringSyncOrBootstrapRestore() async throws {
        let clock = ContinuousSignalingClock()
        let key = Data(repeating: 0x63, count: 32)
        let activeRev = UUID()
        let activeRec = PeerRecord(id: idI, revision: activeRev, name: "iPad-Old", key: Data(repeating: 0x12, count: 32), endpoint: nil)!

        // Subcase 1: `syncAuthoritativeCredential()` runs after tracked pending has expired.
        do {
            let pendingRev = UUID()
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "iPad-SyncPurge", key: key, endpoint: nil)!
            let base = Date(timeIntervalSince1970: 1_700_003_000)
            let wallNow = LockedBox<Date>(base)
            let expiry = base.addingTimeInterval(600.0) // 10 min in future so timer won't fire on its own
            let store = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiry,
                now: { wallNow.value }
            )
            let expiredRevs = LockedBox<[UUID]>([])
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: store,
                clock: clock,
                wallClock: { wallNow.value },
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        expiredRevs.withLock { $0.append(rev) }
                    }
                )
            )

            // Wall clock advances past expiry before the 10-minute timer fires; Keychain recovery
            // calls `syncAuthoritativeCredential()`, whose `store.load()` purges pending.
            wallNow.withLock { $0 = expiry.addingTimeInterval(5.0) }
            let (_, summary) = try await executor.syncAuthoritativeCredential()
            XCTAssertEqual(summary.activeRevision, activeRev)
            XCTAssertNil(summary.pendingRevision)
            XCTAssertEqual(
                expiredRevs.value,
                [pendingRev],
                "syncAuthoritativeCredential() must fire onPendingExpired when store.load() purges a tracked pending revision"
            )

            // Subsequent tickPairing() must NOT double-fire onPendingExpired.
            await executor.tickPairing()
            XCTAssertEqual(expiredRevs.value, [pendingRev], "onPendingExpired must fire at most once")
            await executor.stop()
        }

        // Subcase 2: `restorePendingFromStoreIfNeeded()` runs after a live-tracked pending has expired
        // (e.g. a Keychain bootstrap failure armed retry, a pending credential was tracked, then storage
        // recovered only after the pending entry expired).
        do {
            let pendingRev = UUID()
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "iPad-RestorePurge", key: key, endpoint: nil)!
            let base = Date(timeIntervalSince1970: 1_700_004_000)
            let wallNow = LockedBox<Date>(base)
            let expiry = base.addingTimeInterval(600.0)
            let store = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiry,
                now: { wallNow.value }
            )
            let expiredExp = expectation(description: "restorePendingFromStoreIfNeeded emitted onPendingExpired")
            let expiredRevs = LockedBox<[UUID]>([])
            let credChangedExp = expectation(description: "restorePendingFromStoreIfNeeded published active credential")
            let credChangedFulfilled = LockedBox<Bool>(false)
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: store,
                clock: clock,
                wallClock: { wallNow.value },
                pendingExpiryRetryDelayMs: 30,
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        expiredRevs.withLock { $0.append(rev) }
                        if rev == pendingRev {
                            expiredExp.fulfill()
                        }
                    },
                    onCredentialChanged: { rev, _ in
                        if rev == activeRev {
                            let should = credChangedFulfilled.withLock { done -> Bool in
                                if done { return false }
                                done = true
                                return true
                            }
                            if should { credChangedExp.fulfill() }
                        }
                    }
                )
            )

            // Inject transient storage failure and trigger `syncAuthoritativeCredential()` so
            // `needsAuthoritativeBootstrapSync` and `needsPendingRestoreFromStore` become true
            // while `pendingRev` is ALREADY tracked.
            store.setLoadFailure(.storageFailure("transient keychain lock"))
            do {
                _ = try await executor.syncAuthoritativeCredential()
                XCTFail("Expected syncAuthoritativeCredential to throw while store load fails")
            } catch {}

            // Advance wall clock past expiry BEFORE unlocking storage, then trigger retry via `tickPairing()`.
            wallNow.withLock { $0 = expiry.addingTimeInterval(5.0) }
            store.setLoadFailure(nil)
            await executor.tickPairing()

            await fulfillment(of: [credChangedExp, expiredExp], timeout: 10.0)
            XCTAssertEqual(expiredRevs.value, [pendingRev])
            XCTAssertNil(try store.load().pending)
            // Repeat tickPairing() to ensure no duplicate callback.
            await executor.tickPairing()
            XCTAssertEqual(expiredRevs.value, [pendingRev])
            await executor.stop()
        }
    }

    // MARK: - 7c. Pairing Staging Storage Rejection Reports Local Storage Callback + Wire PairReject(4)

    func testPairingStagingStorageFailureReportsLocalCallbackAndSendsWirePairRejectStorage() async throws {
        let clock = ContinuousSignalingClock()
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let code = try PairingCode.parse("2468-ACEG-1357")
        let priorRev = UUID()
        let priorRecord = PeerRecord(id: idI, revision: priorRev, name: "Prior-iPad", key: Data(repeating: 0x22, count: 32), endpoint: nil)!

        let clientStore = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore(active: [priorRecord])
        serverStore.failNextWrite(.storageFailure("keychain write failed"))

        let storageFailedExp = expectation(description: "receiver onStorageFailed fired on staging failure")
        let storageErrorCount = LockedBox<Int>(0)
        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(
                onStorageFailed: { _ in
                    storageErrorCount.withLock { $0 += 1 }
                    storageFailedExp.fulfill()
                }
            )
        )
        _ = try await executor.issuePairingCode(explicitCode: code)

        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(
                defaultResponse: .success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!)
            ),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
            ]),
            listenerFactory: listenerFactory,
            clock: clock
        )
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let pairLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let client = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(pairLoop.server)
                return pairLoop.client
            },
            clock: clock
        )

        let pairOutcome = await client.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(
                localID: idI,
                localName: "iPad",
                endpoint: endpoint,
                code: code,
                store: clientStore,
                clock: clock
            )
        )

        // 1. Wire reply PairReject(storage = 4) MUST still be transmitted and received by initiator!
        XCTAssertEqual(pairOutcome, .failed(.rejected(.storage)))
        XCTAssertEqual(
            pairLoop.server.sentFrames.last?.frame,
            WireFrame(type: .pairReject, body: Data([PairRejectReason.storage.rawValue])),
            "Server must preserve wire PairReject(4) reply on staging storage failure"
        )

        // 2. Receiver's local onStorageFailed callback MUST fire!
        await fulfillment(of: [storageFailedExp], timeout: 10.0)
        XCTAssertEqual(storageErrorCount.value, 1)

        // 3. Active pairing code and prior stored credential remain intact.
        let stillHasCode = await executor.hasActivePairingCode
        XCTAssertTrue(stillHasCode, "Pairing code must remain active after staging storage failure")
        let loadedServer = try serverStore.load()
        XCTAssertEqual(loadedServer.active.map(\.revision), [priorRev])
        XCTAssertNil(loadedServer.pending)

        await listener.stop()
    }

    func testOfferDeliveredInsideExecutorBeforeAnyPostRegistrationCancellation() async throws {
        enum CancellationTrigger: String, CaseIterable {
            case disconnect
            case peerEviction
            case revokeCredential
            case closeConnection
            case listenerRebind
        }

        let clock = ContinuousSignalingClock()
        let serverIndex: UInt32 = 11
        let clientIndex: UInt32 = 12
        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: clientIndex)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: serverIndex)
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: serverIndex, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: clientIndex, address: clientIP),
        ])

        for trigger in CancellationTrigger.allCases {
            let rev = UUID()
            let key = Data(repeating: 0x33, count: 32)
            let serverRec = PeerRecord(id: idI, revision: rev, name: "iPad", key: key, endpoint: nil)!
            let clientRec = PeerRecord(id: idR, revision: rev, name: "Mac", key: key, endpoint: "\(serverIP):\(port)")!
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let clientStore = InMemoryPairingStore(active: [clientRec])

            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!
            let idProvider = StubIdentityProvider(defaultResponse: .success(identity))
            let listenerFactory = MockTransportListenerFactory()

            let afterEnteredExp = expectation(description: "Paused right after acceptOfferOnAuthority (\(trigger.rawValue))")
            let releaseAfter = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            let events = LockedBox<[String]>([])
            let offeredTicket = LockedBox<UUID?>(nil)
            let cancelExp = expectation(description: "Ticket cancelled (\(trigger.rawValue))")

            let codec = PausingFrameCoreServerCodec(
                inner: CoreServerSignalingCodec(executor: executor),
                pauseFrameType: FrameType.offer.rawValue,
                onPaused: {},
                onCompleted: {},
                onAfterAcceptOffer: {
                    await withCheckedContinuation { cont in
                        releaseAfter.withLock { $0 = cont }
                        afterEnteredExp.fulfill()
                    }
                }
            )

            let listener = SignalingListener(
                codec: codec,
                identityProvider: idProvider,
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { _, ticket, _, _, _, _, _ in
                        offeredTicket.withLock { $0 = ticket }
                        events.withLock { $0.append("offer:\(ticket.uuidString)") }
                    },
                    onTicketCancelled: { _, ticket in
                        events.withLock { $0.append("cancel:\(ticket.uuidString)") }
                        cancelExp.fulfill()
                    }
                )
            )

            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]
            let loop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let clientCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            guard case .success(let ch) = await client.openSession(host: serverIP, port: port, codec: clientCodec) else {
                XCTFail("Expected openSession to succeed (\(trigger.rawValue))")
                await listener.stop()
                return
            }

            let negTask = Task {
                await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=f1\r\n".utf8))
            }

            // Wait until acceptOfferOnAuthority has returned on the executor, BEFORE SignalingListener resumes.
            await fulfillment(of: [afterEnteredExp], timeout: 10.0)

            // CRITICAL: `onOffer` MUST already have been delivered synchronously inside the executor
            // BEFORE SignalingListener even resumed!
            let ticket = try XCTUnwrap(
                offeredTicket.value,
                "onOffer must already be delivered synchronously inside executor before pause (\(trigger.rawValue))"
            )
            XCTAssertEqual(events.value, ["offer:\(ticket.uuidString)"])

            // Trigger cancellation DURING the exact suspension window between executor return and listener resume!
            switch trigger {
            case .disconnect:
                loop.client.close()
            case .peerEviction:
                let evictedID = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [])!
                await idProvider.setDefault(.success(evictedID))
                _ = await listener.reconcile(token: 2, port: port)
            case .revokeCredential:
                _ = try await executor.revokeDevice(revision: rev)
            case .closeConnection:
                await listener.closeConnection(loop.server.connectionID)
            case .listenerRebind:
                _ = await listener.reconcile(token: 2, port: port + 1)
            }

            await fulfillment(of: [cancelExp], timeout: 10.0)
            XCTAssertEqual(
                events.value,
                ["offer:\(ticket.uuidString)", "cancel:\(ticket.uuidString)"],
                "Receiver must observe offer strictly BEFORE cancellation (\(trigger.rawValue))"
            )

            // Now release the pause so SignalingListener resumes from acceptOfferOnAuthority.
            releaseAfter.withLock { c in let r = c; c = nil; return r }?.resume()
            _ = await negTask.value

            // Trigger a second invalidation to verify at most ONE cancellation ever fires.
            await listener.closeConnection(loop.server.connectionID)
            await listener.stop()

            XCTAssertEqual(
                events.value,
                ["offer:\(ticket.uuidString)", "cancel:\(ticket.uuidString)"],
                "Resuming listener or subsequent invalidation must never re-deliver offer or duplicate cancel (\(trigger.rawValue))"
            )
        }
    }

    func testScopedCloseConnectionRevokesPairingAdmissionAndBlocksQueuedConfirmAndDone() async throws {
        let clock = ContinuousSignalingClock()
        let serverIP = Self.serverIP
        let clientIP = Self.clientIP
        let port = Self.port
        let idI = Self.idI
        let idR = Self.idR
        let serverIndex: UInt32 = 11
        let clientIndex: UInt32 = 12
        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: clientIndex)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: serverIndex)
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: serverIndex, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: clientIndex, address: clientIP),
        ])
        let endpoint = try PairingEndpoint(host: serverIP, port: port)
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!

        // Subcase A: Scoped closeConnection while PairConfirmI is queued -> must revoke admission token,
        // abort PairingResponder with registered wait token, remove handlers, and prevent staging!
        do {
            let serverStore = InMemoryPairingStore()
            let stagedCount = LockedBox<Int>(0)
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                callbacks: CoreServerCallbacks(
                    onStagedPending: { _, _, _ in stagedCount.withLock { $0 += 1 } }
                )
            )
            let code = try PairingCode.parse("1234-5678-9ABC")
            _ = try await executor.issuePairingCode(explicitCode: code)

            let pausedExp = expectation(description: "Paused right before PairConfirmI reaches exchange")
            let doneExp = expectation(description: "Queued PairConfirmI step finished")
            let releaseConfirm = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            let codec = PausingFrameCoreServerCodec(
                inner: CoreServerSignalingCodec(executor: executor),
                pauseFrameType: FrameType.pairConfirmI.rawValue,
                onPaused: {
                    await withCheckedContinuation { cont in
                        releaseConfirm.withLock { $0 = cont }
                        pausedExp.fulfill()
                    }
                },
                onCompleted: { doneExp.fulfill() }
            )

            let listenerFactory = MockTransportListenerFactory()
            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]

            let loop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let pairTask = Task {
                await client.pair(
                    host: serverIP,
                    port: port,
                    codec: CoreClientPairingCodec(
                        localID: idI,
                        localName: "iPad",
                        endpoint: endpoint,
                        code: code,
                        store: InMemoryPairingStore(),
                        clock: clock
                    )
                )
            }

            await fulfillment(of: [pausedExp], timeout: 10.0)

            // Scoped connection closure BEFORE releasing the queued PairConfirmI!
            await listener.closeConnection(loop.server.connectionID)

            let activeAfterClose = await executor.activePairingExchangeID
            let openAfterClose = await executor.registeredOpenExchangeCount
            let pairingHandlersAfterClose = await executor.registeredPairingExchangeCount
            XCTAssertNil(activeAfterClose, "Scoped closeConnection must abort active PairingResponder exchange")
            XCTAssertEqual(openAfterClose, 0, "Scoped closeConnection must revoke open exchange admission token")
            XCTAssertEqual(pairingHandlersAfterClose, 0, "Scoped closeConnection must remove pairing handlers")

            // Release the queued PairConfirmI holding the revoked token and wait token.
            releaseConfirm.withLock { c in let r = c; c = nil; return r }?.resume()
            await fulfillment(of: [doneExp], timeout: 10.0)
            let pairOutcome = await pairTask.value
            if case .failed = pairOutcome {
                // Expected failure
            } else {
                XCTFail("Expected pairing to fail after scoped closeConnection, got \(pairOutcome)")
            }

            let loadedAfter = try serverStore.load()
            XCTAssertNil(loadedAfter.pending, "Queued PairConfirmI after scoped closeConnection must NOT stage pending credential")
            XCTAssertTrue(loadedAfter.active.isEmpty)
            XCTAssertEqual(stagedCount.value, 0)
            let stillHasCode = await executor.hasActivePairingCode
            XCTAssertTrue(stillHasCode, "Pairing code must remain valid (not consumed by revoked PairConfirmI)")

            await listener.stop()
        }

        // Subcase B: Scoped closeConnection while PairDone is queued -> must revoke admission token,
        // abort PairingResponder, and prevent promoting pending credential to active!
        do {
            let priorRev = UUID()
            let priorRec = PeerRecord(id: idI, revision: priorRev, name: "Prior", key: Data(repeating: 0xAA, count: 32), endpoint: nil)!
            let serverStore = InMemoryPairingStore(active: [priorRec])
            let promotedCount = LockedBox<Int>(0)
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                callbacks: CoreServerCallbacks(
                    onPromoted: { _, _ in promotedCount.withLock { $0 += 1 } }
                )
            )
            let code = try PairingCode.parse("2345-6789-ABCD")
            _ = try await executor.issuePairingCode(explicitCode: code)

            let pausedExp = expectation(description: "Paused right before PairDone reaches exchange")
            let doneExp = expectation(description: "Queued PairDone step finished")
            let releaseDone = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            let codec = PausingFrameCoreServerCodec(
                inner: CoreServerSignalingCodec(executor: executor),
                pauseFrameType: FrameType.pairDone.rawValue,
                onPaused: {
                    await withCheckedContinuation { cont in
                        releaseDone.withLock { $0 = cont }
                        pausedExp.fulfill()
                    }
                },
                onCompleted: { doneExp.fulfill() }
            )

            let listenerFactory = MockTransportListenerFactory()
            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]

            let loop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let pairTask = Task {
                await client.pair(
                    host: serverIP,
                    port: port,
                    codec: CoreClientPairingCodec(
                        localID: idI,
                        localName: "iPad-New",
                        endpoint: endpoint,
                        code: code,
                        store: InMemoryPairingStore(),
                        clock: clock
                    )
                )
            }

            await fulfillment(of: [pausedExp], timeout: 10.0)

            let stagedBeforeClose = try XCTUnwrap(try serverStore.load().pending)
            // Scoped connection closure BEFORE releasing queued PairDone!
            await listener.closeConnection(loop.server.connectionID)

            let activeAfterClose = await executor.activePairingExchangeID
            let openAfterClose = await executor.registeredOpenExchangeCount
            let pairingHandlersAfterClose = await executor.registeredPairingExchangeCount
            XCTAssertNil(activeAfterClose, "Scoped closeConnection must abort active awaitingPairDone exchange")
            XCTAssertEqual(openAfterClose, 0, "Scoped closeConnection must revoke open exchange admission token")
            XCTAssertEqual(pairingHandlersAfterClose, 0, "Scoped closeConnection must remove pairing handlers")

            // Release the queued PairDone holding the revoked token and wait token.
            releaseDone.withLock { c in let r = c; c = nil; return r }?.resume()
            await fulfillment(of: [doneExp], timeout: 10.0)
            _ = await pairTask.value

            let loadedAfter = try serverStore.load()
            XCTAssertEqual(loadedAfter.active.map(\.revision), [priorRev], "Queued PairDone after scoped closeConnection must NOT promote pending credential")
            XCTAssertEqual(loadedAfter.pending?.revision, stagedBeforeClose.revision, "Pending record remains staged for 10 min, not promoted")
            XCTAssertEqual(promotedCount.value, 0)

            await listener.stop()
        }
    }

    func testAnswerRequiresExplicitCommitClosureEnforcedByTypeSystem() async throws {
        // Compile-time type witness: `reply` and `reject` accept ONLY `NonAnswerReply`,
        // `commitAnswer` requires a non-defaulted explicit commit closure, and
        // `AnswerCommitDecision.refuse` accepts ONLY `NonAnswerReply`.
        let replyFn: @Sendable (isolated SignalingListener) -> @Sendable (UUID, UUID, UUID, NonAnswerReply) async -> Result<Void, SignalFailure> =
            SignalingListener.reply(linkID:ticket:session:reply:)
        let rejectFn: @Sendable (isolated SignalingListener) -> @Sendable (UUID, UUID, UUID, NonAnswerReply) async -> Result<Void, SignalFailure> =
            SignalingListener.reject(linkID:ticket:session:reply:)
        let commitAnswerFn: @Sendable (isolated SignalingListener) -> @Sendable (
            UUID,
            UUID,
            UUID,
            Data,
            @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
        ) async -> Result<Void, SignalFailure> =
            SignalingListener.commitAnswer(linkID:ticket:session:sdp:commit:)
        let refuseCtor: (NonAnswerReply, SignalFailure) -> AnswerCommitDecision = AnswerCommitDecision.refuse(reply:failure:)
        _ = (replyFn, rejectFn, commitAnswerFn, refuseCtor)

        XCTAssertNil(NonAnswerReply(.answer(Data("v=0\r\n".utf8))), "Reply.answer must NOT convert to NonAnswerReply")
        XCTAssertEqual(NonAnswerReply(.busy), .busy)
        XCTAssertEqual(NonAnswerReply(.noCandidate), .noCandidate)
        XCTAssertEqual(NonAnswerReply(.internalError), .internalError)
        XCTAssertEqual(NonAnswerReply(.notRecognised), .notRecognised)
        XCTAssertEqual(NonAnswerReply(.close), .close)

        let clock = ContinuousSignalingClock()
        let serverIP = Self.serverIP
        let clientIP = Self.clientIP
        let port = Self.port
        let idI = Self.idI
        let idR = Self.idR
        let rev = UUID()
        let key = Data(repeating: 0x44, count: 32)
        let serverRec = PeerRecord(id: idI, revision: rev, name: "iPad", key: key, endpoint: nil)!
        let clientRec = PeerRecord(id: idR, revision: rev, name: "Mac", key: key, endpoint: "\(serverIP):\(port)")!
        let serverStore = InMemoryPairingStore(active: [serverRec])
        let clientStore = InMemoryPairingStore(active: [clientRec])

        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
        let codec = CoreServerSignalingCodec(executor: executor)
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
        ])
        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let listenerFactory = MockTransportListenerFactory()

        let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let offerExpBox = LockedBox<XCTestExpectation?>(nil)

        let listener = SignalingListener(
            codec: codec,
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: serverInterfaces,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    heldOffer.withLock { $0 = (linkID, ticket, session) }
                    offerExpBox.value?.fulfill()
                }
            )
        )
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        // 1. Even calling CoreSessionServerExchange.encodeReply(.answer) directly fails closed (.malformed, no frame).
        let directExchange = CoreSessionServerExchange(exchangeID: UUID(), executor: executor, admissionToken: nil)
        let blockedDirect = await directExchange.encodeReply(.answer(Data("v=0\r\ns=bypass\r\n".utf8)))
        XCTAssertNil(blockedDirect.frame, "CoreSessionServerExchange must never encode an Answer without commitAnswer")
        XCTAssertEqual(blockedDirect.commitFailure, .malformed)

        // 2. Receiver commit closure refusing with NonAnswerReply(.busy) prevents Answer and sends Reject(4).
        do {
            let exp = expectation(description: "Offer 1 received")
            offerExpBox.withLock { $0 = exp }
            let loop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let cCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            guard case .success(let ch) = await client.openSession(host: serverIP, port: port, codec: cCodec) else {
                XCTFail("Expected openSession 1 to succeed")
                await listener.stop()
                return
            }
            let negTask = Task { await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=o1\r\n".utf8)) }
            await fulfillment(of: [exp], timeout: 10.0)

            let held = try XCTUnwrap(heldOffer.value)
            let closureInvoked = LockedBox(false)
            let commitRes = await listener.commitAnswer(
                linkID: held.linkID,
                ticket: held.ticket,
                session: held.session,
                sdp: Data("v=0\r\ns=ans1\r\n".utf8)
            ) { ctx in
                XCTAssertEqual(ctx.linkID, held.linkID)
                XCTAssertEqual(ctx.ticket, held.ticket)
                XCTAssertEqual(ctx.revision, rev)
                closureInvoked.withLock { $0 = true }
                return .refuse(reply: .busy, failure: .busy)
            }
            XCTAssertTrue(closureInvoked.value)
            if case .failure(let err) = commitRes {
                XCTAssertEqual(err, .busy)
            } else {
                XCTFail("Expected commitAnswer refusal to return .failure(.busy)")
            }
            let negResult = await negTask.value
            XCTAssertEqual(negResult, .failure(.busy))
        }

        // 3. Explicit .commit in commitAnswer signs and sends Answer; reject(.noCandidate) sends Reject(7).
        do {
            let exp = expectation(description: "Offer 2 received")
            offerExpBox.withLock { $0 = exp }
            let loop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let cCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            guard case .success(let ch) = await client.openSession(host: serverIP, port: port, codec: cCodec) else {
                XCTFail("Expected openSession 2 to succeed")
                await listener.stop()
                return
            }
            let negTask = Task { await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=o2\r\n".utf8)) }
            await fulfillment(of: [exp], timeout: 10.0)

            let held = try XCTUnwrap(heldOffer.value)
            let ansSDP = Data("v=0\r\ns=ans2\r\n".utf8)
            let commitRes = await listener.commitAnswer(
                linkID: held.linkID,
                ticket: held.ticket,
                session: held.session,
                sdp: ansSDP
            ) { _ in .commit }
            if case .failure(let err) = commitRes {
                XCTFail("Expected commitAnswer .commit to succeed, got \(err)")
            }
            let negResult = await negTask.value
            XCTAssertEqual(negResult, .success(ansSDP))
        }

        do {
            let exp = expectation(description: "Offer 3 received")
            offerExpBox.withLock { $0 = exp }
            let loop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let cCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            guard case .success(let ch) = await client.openSession(host: serverIP, port: port, codec: cCodec) else {
                XCTFail("Expected openSession 3 to succeed")
                await listener.stop()
                return
            }
            let negTask = Task { await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=o3\r\n".utf8)) }
            await fulfillment(of: [exp], timeout: 10.0)

            let held = try XCTUnwrap(heldOffer.value)
            let rejRes = await listener.reject(
                linkID: held.linkID,
                ticket: held.ticket,
                session: held.session,
                reply: .noCandidate
            )
            if case .failure(let err) = rejRes {
                XCTFail("Expected reject(.noCandidate) wire write to succeed, got \(err)")
            }
            let negResult = await negTask.value
            XCTAssertEqual(negResult, .failure(.noCandidate))
        }

        await listener.stop()
    }

    func testExecutorTransactionalReplaceRevokeEvictAndStopInvalidateImmediatelyBeforeReturn() async throws {
        let clock = ContinuousSignalingClock()
        let serverIP = Self.serverIP
        let clientIP = Self.clientIP
        let otherIP = Self.otherClientIP
        let port = Self.port
        let idI = Self.idI
        let idR = Self.idR
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
        ])
        let otherInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun6", index: 13, address: otherIP),
        ])
        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let otherClientBoundary = LinkBoundary(local: otherIP, remote: serverIP, index: 13)
        let otherServerBoundary = LinkBoundary(local: serverIP, remote: otherIP, index: 11)

        // Subcase A: replaceCredential immediately invalidates held Offer ticket, queued in-flight reply write,
        // open Hello->Challenge session exchange, and open pairing exchange, AND reports onCredentialChanged
        // + onPromoted + onTicketCancelled synchronously BEFORE returning (and BEFORE any Answer commit)!
        do {
            let rev1 = UUID()
            let key1 = Data(repeating: 0x11, count: 32)
            let key2 = Data(repeating: 0x22, count: 32)
            let rec1 = PeerRecord(id: idI, revision: rev1, name: "iPad1", key: key1, endpoint: nil)!
            let clientRec1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: "\(serverIP):\(port)")!

            let serverStore = InMemoryPairingStore(active: [rec1])
            let eventLog = LockedBox<[String]>([])
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                callbacks: CoreServerCallbacks(
                    onPromoted: { rev, inv in
                        eventLog.withLock { $0.append("promoted:\(rev):\(inv.count)") }
                    },
                    onCredentialChanged: { active, inv in
                        eventLog.withLock { $0.append("cred:\(active?.uuidString ?? "nil"):\(inv.count)") }
                    },
                    onStorageFailed: { _ in
                        eventLog.withLock { $0.append("storageFailed") }
                    }
                )
            )
            let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP, otherIP])!
            let listenerFactory = MockTransportListenerFactory()
            let heldOffers = LockedBox<[(linkID: UUID, ticket: UUID, session: UUID)]>([])
            let offer1Exp = expectation(description: "Offer 1 held")
            let offer2Exp = expectation(description: "Offer 2 held for queued write")

            let listener = SignalingListener(
                codec: CoreServerSignalingCodec(executor: executor),
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        let idx = heldOffers.withLock { arr -> Int in
                            arr.append((linkID, ticket, session))
                            return arr.count
                        }
                        if idx == 1 { offer1Exp.fulfill() }
                        if idx == 2 { offer2Exp.fulfill() }
                    },
                    onTicketCancelled: { _, ticket in
                        eventLog.withLock { $0.append("cancel:\(ticket.uuidString)") }
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]

            // 1. Held Offer ticket under rev1.
            let loop1 = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client1 = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop1.server)
                    return loop1.client
                },
                clock: clock
            )
            let clientStore1 = InMemoryPairingStore(active: [clientRec1])
            guard case .success(let ch1) = await client1.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec1, store: clientStore1, clock: clock)
            ) else {
                XCTFail("Expected openSession 1")
                await listener.stop()
                return
            }
            let neg1 = Task { await ch1.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=h1\r\n".utf8)) }
            await fulfillment(of: [offer1Exp], timeout: 10.0)

            // 2. Queued in-flight reply write under rev1 (held in final write until closed).
            let loop2 = LoopbackConnectionPair(
                clientBoundary: clientBoundary,
                serverBoundary: serverBoundary,
                holdServerFinalWrite: true
            )
            let client2 = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop2.server)
                    return loop2.client
                },
                clock: clock
            )
            guard case .success(let ch2) = await client2.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec1, store: clientStore1, clock: clock)
            ) else {
                XCTFail("Expected openSession 2")
                await listener.stop()
                return
            }
            let neg2 = Task { await ch2.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=h2\r\n".utf8)) }
            await fulfillment(of: [offer2Exp], timeout: 10.0)
            let held2 = heldOffers.value[1]
            let commit2Task = Task {
                await listener.commitAnswer(
                    linkID: held2.linkID,
                    ticket: held2.ticket,
                    session: held2.session,
                    sdp: Data("v=0\r\ns=ans2\r\n".utf8)
                ) { _ in .commit }
            }
            defer {
                commit2Task.cancel()
                loop2.client.close()
                loop2.server.close()
            }
            let queued2 = await loop2.server.waitUntilFinalWriteQueued(timeoutMs: 10_000)
            guard queued2 else {
                XCTFail("Timed out waiting for loop2 held final write to be enqueued")
                commit2Task.cancel()
                await listener.stop()
                return
            }

            // 3. Open Hello->Challenge session exchange under rev1 (awaiting Offer).
            let loop3 = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let client3 = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loop3.server)
                    return loop3.client
                },
                clock: clock
            )
            guard case .success(let ch3) = await client3.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec1, store: clientStore1, clock: clock)
            ) else {
                XCTFail("Expected openSession 3")
                await listener.stop()
                return
            }

            // 4. First verify storage failure on replaceCredential leaves everything intact and fires onStorageFailed.
            serverStore.failNextWrite(.storageFailure("disk full"))
            do {
                _ = try await executor.replaceCredential(id: idI, name: "iPad2", key: key2)
                XCTFail("Expected replaceCredential to throw on store write failure")
            } catch {
                // Expected
            }
            XCTAssertEqual(eventLog.value, ["storageFailed"])
            let stillPendingCount = await listener.pendingTicketCount
            XCTAssertEqual(stillPendingCount, 1, "Failed replaceCredential must preserve held ticket")

            // 5. Successful replaceCredential MUST generate a fresh revision and invalidate ALL 3 synchronously BEFORE returning!
            let held1 = heldOffers.value[0]
            let rev2 = try await executor.replaceCredential(id: idI, name: "iPad2", key: key2)
            XCTAssertNotEqual(rev2, rev1)

            // Synchronously observable immediately on return — BEFORE any commitAnswer on held1!
            let ticketsAfterReplace = await listener.pendingTicketCount
            XCTAssertEqual(ticketsAfterReplace, 0)
            XCTAssertTrue(loop2.server.isClosedSnapshot, "In-flight queued write for rev1 must be closed immediately on replaceCredential")
            XCTAssertTrue(loop3.server.isClosedSnapshot, "Open Hello->Challenge exchange snapshotted under rev1 must be closed immediately")
            XCTAssertEqual(
                eventLog.value,
                [
                    "storageFailed",
                    "cancel:\(held1.ticket.uuidString)",
                    "promoted:\(rev2):1",
                    "cred:\(rev2.uuidString):1",
                ],
                "replaceCredential must invalidate held tickets and deliver onPromoted + onCredentialChanged before returning"
            )
            let summary = try await executor.credentialSummary()
            XCTAssertEqual(summary.activeRevision, rev2)
            XCTAssertNil(summary.pendingRevision)

            let neg1Res = await neg1.value
            XCTAssertEqual(neg1Res, .failure(.notRecognised))
            _ = await commit2Task.value
            _ = await neg2.value
            await ch3.close()
            await listener.stop()
        }

        // Subcase B: evictPeer(clientIP) immediately invalidates clientIP's ticket while preserving otherIP,
        // and executor.stop() immediately cancels everything and fires onStopped before returning.
        do {
            let rev = UUID()
            let key = Data(repeating: 0x77, count: 32)
            let rec = PeerRecord(id: idI, revision: rev, name: "iPad", key: key, endpoint: nil)!
            let clientRec = PeerRecord(id: idR, revision: rev, name: "Mac", key: key, endpoint: "\(serverIP):\(port)")!
            let serverStore = InMemoryPairingStore(active: [rec])
            let clientStore = InMemoryPairingStore(active: [clientRec])

            let evictedPeers = LockedBox<[String]>([])
            let stoppedCount = LockedBox<Int>(0)
            let cancelledTickets = LockedBox<[UUID]>([])
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                callbacks: CoreServerCallbacks(
                    onPeerEvicted: { ip in evictedPeers.withLock { $0.append(ip) } },
                    onStopped: { stoppedCount.withLock { $0 += 1 } }
                )
            )
            let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP, otherIP])!
            let listenerFactory = MockTransportListenerFactory()
            let offersByIP = LockedBox<[String: (linkID: UUID, ticket: UUID, session: UUID)]>([:])
            let offerAExp = expectation(description: "Offer from clientIP")
            let offerBExp = expectation(description: "Offer from otherIP")

            let listener = SignalingListener(
                codec: CoreServerSignalingCodec(executor: executor),
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, boundary, _ in
                        offersByIP.withLock { $0[boundary.remoteAddress] = (linkID, ticket, session) }
                        if boundary.remoteAddress == clientIP { offerAExp.fulfill() }
                        if boundary.remoteAddress == otherIP { offerBExp.fulfill() }
                    },
                    onTicketCancelled: { _, ticket in
                        cancelledTickets.withLock { $0.append(ticket) }
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: port)
            let mockListener = listenerFactory.created.value[0]

            let loopA = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let clientA = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loopA.server)
                    return loopA.client
                },
                clock: clock
            )
            let loopB = LoopbackConnectionPair(clientBoundary: otherClientBoundary, serverBoundary: otherServerBoundary)
            let clientB = SignalingClient(
                interfaceProvider: otherInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    mockListener.accept(loopB.server)
                    return loopB.client
                },
                clock: clock
            )

            guard case .success(let chA) = await clientA.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            ),
                  case .success(let chB) = await clientB.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            ) else {
                XCTFail("Expected both peers to openSession")
                await listener.stop()
                return
            }

            let negA = Task { await chA.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=a\r\n".utf8)) }
            let negB = Task { await chB.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=b\r\n".utf8)) }
            await fulfillment(of: [offerAExp, offerBExp], timeout: 10.0)

            let ticketA = try XCTUnwrap(offersByIP.value[clientIP]?.ticket)
            let ticketB = try XCTUnwrap(offersByIP.value[otherIP]?.ticket)

            // Evict clientIP alone -> ticketA cancelled immediately before return, ticketB stays live!
            await executor.evictPeer(clientIP)
            XCTAssertEqual(evictedPeers.value, [clientIP])
            XCTAssertEqual(cancelledTickets.value, [ticketA])
            let remainingAfterEvict = await listener.pendingTicketCount
            XCTAssertEqual(remainingAfterEvict, 1)

            // Now executor.stop(notifyTicketCancellation: true) -> ticketB cancelled & onStopped delivered before return!
            await executor.stop(invalidateIdentity: true, notifyTicketCancellation: true)
            XCTAssertEqual(stoppedCount.value, 1)
            XCTAssertEqual(cancelledTickets.value, [ticketA, ticketB])
            let remainingAfterStop = await listener.pendingTicketCount
            XCTAssertEqual(remainingAfterStop, 0)

            _ = await negA.value
            _ = await negB.value
            await listener.stop()
        }
    }

    func testFailedPendingPromotionThroughOfferReportsStorageFailedWithSilentWireClosure() async throws {
        let clock = ContinuousSignalingClock()
        let serverIP = Self.serverIP
        let clientIP = Self.clientIP
        let port = Self.port
        let idI = Self.idI
        let idR = Self.idR
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
        ])
        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let endpoint = try PairingEndpoint(host: serverIP, port: port)

        let priorRev = UUID()
        let priorRec = PeerRecord(id: idI, revision: priorRev, name: "Prior", key: Data(repeating: 0xAA, count: 32), endpoint: nil)!
        let serverStore = InMemoryPairingStore(active: [priorRec])
        let clientStore = InMemoryPairingStore()

        let storageFailures = LockedBox<[String]>([])
        let storageFailedExp = expectation(description: "onStorageFailed fired on failed Offer pending promotion")
        let promotedRevs = LockedBox<[UUID]>([])
        let credChanges = LockedBox<[UUID?]>([])
        let offerCount = LockedBox<Int>(0)
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let answerSDP = Data("v=0\r\ns=retry-ok\r\n".utf8)

        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(
                onPromoted: { rev, _ in promotedRevs.withLock { $0.append(rev) } },
                onCredentialChanged: { active, _ in credChanges.withLock { $0.append(active) } },
                onStorageFailed: { err in
                    storageFailures.withLock { $0.append(err) }
                    storageFailedExp.fulfill()
                }
            )
        )
        let code = try PairingCode.parse("7777-8888-9999")
        _ = try await executor.issuePairingCode(explicitCode: code)

        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!
        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: serverInterfaces,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    offerCount.withLock { $0 += 1 }
                    Task {
                        _ = await listenerBox.value?.commitAnswer(
                            linkID: linkID,
                            ticket: ticket,
                            session: session,
                            sdp: answerSDP
                        ) { _ in .commit }
                    }
                }
            )
        )
        listenerBox.withLock { $0 = listener }
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        // 1. Pair with dropped PairDone so pending record is staged while active remains priorRev.
        let pairLoop = LoopbackConnectionPair(
            clientBoundary: clientBoundary,
            serverBoundary: serverBoundary,
            dropClientFinalWriteWith: .unavailable
        )
        let pairClient = SignalingClient(
            interfaceProvider: clientInterfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(pairLoop.server)
                return pairLoop.client
            },
            clock: clock
        )
        let pairRes = await pairClient.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(
                localID: idI,
                localName: "iPad-New",
                endpoint: endpoint,
                code: code,
                store: clientStore,
                clock: clock
            )
        )
        guard case .completedUnconfirmedPairDone(let pendingRev, _, _) = pairRes else {
            XCTFail("Expected completedUnconfirmedPairDone, got \(pairRes)")
            await listener.stop()
            return
        }
        let clientPinned = try XCTUnwrap(try clientStore.load().active.first)
        XCTAssertEqual(clientPinned.revision, pendingRev)
        let serverStaged = try XCTUnwrap(try serverStore.load().pending)
        XCTAssertEqual(try serverStore.load().active.map(\.revision), [priorRev])

        // 2. Inject storage write failure on the pending promotion write during Offer!
        serverStore.failNextWrite(.storageFailure("keychain write failed on offer promote"))

        let failedLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let sessionClient1 = SignalingClient(
            interfaceProvider: clientInterfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(failedLoop.server)
                return failedLoop.client
            },
            clock: clock
        )
        guard case .success(let ch1) = await sessionClient1.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientPinned, store: clientStore, clock: clock)
        ) else {
            XCTFail("Expected openSession under pending credential to reach Offer step")
            await listener.stop()
            return
        }
        let negFail = await ch1.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=promote-fail\r\n".utf8))

        // 3. Assert local storage failure callback fired AND wire closure remained completely silent!
        await fulfillment(of: [storageFailedExp], timeout: 10.0)
        XCTAssertEqual(storageFailures.value.count, 1)
        XCTAssertTrue(storageFailures.value[0].contains("promote"), "Expected promote failure message, got \(storageFailures.value[0])")
        XCTAssertEqual(
            failedLoop.server.sentFrames.map(\.frame.rawType),
            [FrameType.challenge.rawValue],
            "Failed Offer pending promotion must close silently on the wire (only Challenge sent, no Reject/RejectPlain/Answer)"
        )
        XCTAssertEqual(negFail, .failure(.cancelled))
        XCTAssertEqual(offerCount.value, 0, "Failed promotion must deny admission and never dispatch onOffer")
        XCTAssertTrue(promotedRevs.value.isEmpty)
        XCTAssertTrue(credChanges.value.isEmpty)

        // 4. Both active and pending remain intact after failed write.
        let loadedAfterFail = try serverStore.load()
        XCTAssertEqual(loadedAfterFail.active.map(\.revision), [priorRev])
        XCTAssertEqual(loadedAfterFail.pending?.revision, serverStaged.revision)

        // 5. Retry after storage recovers promotes pending cleanly and completes session!
        let okLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let sessionClient2 = SignalingClient(
            interfaceProvider: clientInterfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(okLoop.server)
                return okLoop.client
            },
            clock: clock
        )
        guard case .success(let ch2) = await sessionClient2.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientPinned, store: clientStore, clock: clock)
        ) else {
            XCTFail("Expected retry openSession to succeed")
            await listener.stop()
            return
        }
        let negOk = await ch2.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=promote-ok\r\n".utf8))
        XCTAssertEqual(negOk, .success(answerSDP))
        XCTAssertEqual(promotedRevs.value, [serverStaged.revision])
        XCTAssertEqual(credChanges.value, [serverStaged.revision])
        XCTAssertEqual(offerCount.value, 1)

        await listener.stop()
    }

    func testReplaceCredentialAlwaysGeneratesFreshNeverReusedRevisionAndInvalidatesHeldOffer() async throws {
        let clock = ContinuousSignalingClock()
        let rev1 = UUID()
        let pendingRev = UUID()
        let key1 = Data(repeating: 0x31, count: 32)
        let keyPending = Data(repeating: 0x30, count: 32)
        let key2 = Data(repeating: 0x32, count: 32)
        let key3 = Data(repeating: 0x33, count: 32)
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
        ])
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverRec1 = PeerRecord(id: idI, revision: rev1, name: "iPad", key: key1, endpoint: nil)!
        let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "iPadPending", key: keyPending, endpoint: nil)!
        let clientRec1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: "\(serverIP):\(port)")!
        let serverStore = InMemoryPairingStore(
            active: [serverRec1],
            pending: pendingRec,
            expiry: Date().addingTimeInterval(300)
        )
        let clientStore = InMemoryPairingStore(active: [clientRec1])

        // Adversarial revision generator that attempts to reuse active rev1, pendingRev, and
        // previously allocated revisions before finally returning distinct UUIDs.
        let plannedRevisions = LockedBox<[UUID]>([rev1, pendingRev, rev1])
        let invalidatedHistory = LockedBox<[(active: UUID?, invalidated: [UUID])]>([])
        let promotedRevisions = LockedBox<[UUID]>([])
        let pairPromotedExp = expectation(description: "Paired revision promoted")
        let awaitPairPromote = LockedBox(false)
        let cancelledTickets = LockedBox<[UUID]>([])
        let offerExp = expectation(description: "Offer held under rev1")
        let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)

        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            newRevision: {
                plannedRevisions.withLock { queue in
                    queue.isEmpty ? rev1 : queue.removeFirst()
                }
            },
            callbacks: CoreServerCallbacks(
                onPromoted: { rev, _ in
                    promotedRevisions.withLock { $0.append(rev) }
                    if awaitPairPromote.value {
                        pairPromotedExp.fulfill()
                    }
                },
                onCredentialChanged: { active, invalidated in
                    invalidatedHistory.withLock { $0.append((active, invalidated)) }
                }
            )
        )
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!
        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: serverInterfaces,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    heldOffer.withLock { $0 = (linkID, ticket, session) }
                    offerExp.fulfill()
                },
                onTicketCancelled: { _, ticket in
                    cancelledTickets.withLock { $0.append(ticket) }
                }
            )
        )
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let loop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let client = SignalingClient(
            interfaceProvider: clientInterfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(loop.server)
                return loop.client
            },
            clock: clock
        )
        guard case .success(let ch) = await client.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec1, store: clientStore, clock: clock)
        ) else {
            XCTFail("Expected openSession under rev1")
            await listener.stop()
            return
        }
        let negTask = Task { await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=p1\r\n".utf8)) }
        await fulfillment(of: [offerExp], timeout: 10.0)
        let held = try XCTUnwrap(heldOffer.value)

        // Caller cannot supply a revision; replaceCredential generates a fresh one inside the transaction
        // and refuses to reuse rev1 or pendingRev even though newRevision tries to return them.
        let rev2 = try await executor.replaceCredential(id: idI, name: "iPad", key: key2)
        XCTAssertNotEqual(rev2, rev1, "replaceCredential must never reuse active rev1")
        XCTAssertNotEqual(rev2, pendingRev, "replaceCredential must never reuse pendingRev")

        let summary = try await executor.credentialSummary()
        XCTAssertEqual(summary.activeRevision, rev2)
        XCTAssertNil(summary.pendingRevision)
        XCTAssertEqual(Set(invalidatedHistory.value.last?.invalidated ?? []), Set([rev1, pendingRev]))
        let ticketsAfter = await listener.pendingTicketCount
        XCTAssertEqual(ticketsAfter, 0, "Held rev1 Offer must be invalidated on credential replacement")
        XCTAssertEqual(cancelledTickets.value, [held.ticket])

        let commitCalled = LockedBox(false)
        let commitRes = await listener.commitAnswer(
            linkID: held.linkID,
            ticket: held.ticket,
            session: held.session,
            sdp: Data("v=0\r\ns=ans\r\n".utf8)
        ) { _ in
            commitCalled.withLock { $0 = true }
            return .commit
        }
        XCTAssertFalse(commitCalled.value, "Former rev1 Offer must never commit an Answer signed with key1")
        if case .failure(let err) = commitRes {
            XCTAssertEqual(err, .notRecognised)
        } else {
            XCTFail("Expected commitAnswer to fail with .notRecognised, got \(commitRes)")
        }
        let negOutcome = await negTask.value
        XCTAssertEqual(negOutcome, .failure(.notRecognised))

        // A subsequent replacement (even when newRevision tries to hand back rev2 and rev1) must generate
        // yet another unique revision and never reuse rev1, pendingRev, or rev2.
        plannedRevisions.withLock { $0 = [rev2, rev1, pendingRev] }
        let rev3 = try await executor.replaceCredential(id: idI, name: "iPad3", key: key3)
        XCTAssertEqual(Set([rev1, pendingRev, rev2, rev3]).count, 4, "Revisions must never be reused")
        let summary3 = try await executor.credentialSummary()
        XCTAssertEqual(summary3.activeRevision, rev3)

        // Pairing staging also never reuses any prior revision even when newRevision tries to collide.
        plannedRevisions.withLock { $0 = [rev3, rev2, rev1, pendingRev] }
        awaitPairPromote.withLock { $0 = true }
        let code = try PairingCode.parse("0123-4567-89AB")
        _ = try await executor.issuePairingCode(explicitCode: code)
        let pairLoop = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let pairClient = SignalingClient(
            interfaceProvider: clientInterfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(pairLoop.server)
                return pairLoop.client
            },
            clock: clock
        )
        let pairClientStore = InMemoryPairingStore()
        let pairEndpoint = try PairingEndpoint(host: serverIP, port: port)
        let pairRes = await pairClient.pair(
            host: serverIP,
            port: port,
            codec: CoreClientPairingCodec(
                localID: idI,
                localName: "iPad4",
                endpoint: pairEndpoint,
                code: code,
                store: pairClientStore,
                clock: clock
            )
        )
        guard case .completed = pairRes else {
            XCTFail("Expected pairing to succeed, got \(pairRes)")
            await listener.stop()
            return
        }
        await fulfillment(of: [pairPromotedExp], timeout: 10.0)
        let summary4 = try await executor.credentialSummary()
        let rev4 = try XCTUnwrap(summary4.activeRevision)
        XCTAssertEqual(Set([rev1, pendingRev, rev2, rev3, rev4]).count, 5, "Paired revision must never reuse any prior revision")

        await listener.stop()
    }

    func testHandleFrameNeverAcceptsOrPromotesOfferWithoutAcceptOfferTransaction() async throws {
        let clock = ContinuousSignalingClock()
        let revPending = UUID()
        let keyPending = Data(repeating: 0x5B, count: 32)
        let pendingRec = PeerRecord(id: idI, revision: revPending, name: "iPadPending", key: keyPending, endpoint: nil)!
        let clientPendingRec = PeerRecord(id: idR, revision: revPending, name: "Mac", key: keyPending, endpoint: "\(serverIP):\(port)")!
        let serverStore = InMemoryPairingStore(active: [], pending: pendingRec, expiry: Date().addingTimeInterval(300))

        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!
        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: serverInterfaces,
            listenerFactory: listenerFactory,
            clock: clock
        )
        _ = await listener.reconcile(token: 1, port: port)

        let boundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)
        let exID = UUID()
        let opened = await executor.openExchange(
            exchangeID: exID,
            kind: .session,
            boundary: boundary,
            closeConnection: {}
        )
        XCTAssertTrue(opened.admitted)
        let exchange = CoreSessionServerExchange(exchangeID: exID, executor: executor, admissionToken: opened.token)

        var initiator = SessionInitiator(localID: idI, pinnedPeer: clientPendingRec)
        guard case .sendHello(let helloBytes, _) = try initiator.start(nowMs: clock.nowMs()),
              let helloFrame = try? FrameCodec.decodeSingle(helloBytes, requireKnownType: true)
        else {
            XCTFail("Expected Hello frame")
            await listener.stop()
            return
        }

        let helloAction = await exchange.handleFrame(helloFrame, waitToken: nil)
        guard case .sendAndContinue(let challengeFrame, let offerWait) = helloAction,
              case .readyForOffer = initiator.receiveChallenge(challengeFrame, nowMs: clock.nowMs()),
              case .sendOffer(let offerBytes, _) = initiator.buildOffer(
                  session: UUID(),
                  sdp: Data("v=0\r\ns=bypass\r\n".utf8),
                  nowMs: clock.nowMs()
              ),
              let offerFrame = try? FrameCodec.decodeSingle(offerBytes, requireKnownType: true)
        else {
            XCTFail("Expected Challenge -> Offer frames")
            await listener.stop()
            return
        }

        // Calling handleFrame with an Offer MUST NOT authenticate or promote pending credentials!
        // Offers may ONLY be accepted via `acceptOffer`.
        let offerAction = await exchange.handleFrame(offerFrame, waitToken: offerWait.token)
        XCTAssertEqual(offerAction, .close, "handleFrame must reject Offer frames instead of bypassing acceptOffer")
        let summaryAfter = try await executor.credentialSummary()
        XCTAssertNil(summaryAfter.activeRevision, "handleFrame must never promote a pending credential")
        XCTAssertEqual(summaryAfter.pendingRevision, revPending, "Pending credential must remain unpromoted")

        await listener.stop()
    }

    func testPendingExpiryRestoredOnExecutorReactivation() async throws {
        let clock = ContinuousSignalingClock()
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!

        // Subcase A: Pending expiry is still in the future when stopped -> reactivated via reconcile ->
        // pending expiry timer MUST resume automatically and fire onPendingExpired without tickPairing()!
        do {
            let activeRev = UUID()
            let pendingRev = UUID()
            let activeRec = PeerRecord(id: idI, revision: activeRev, name: "Active", key: Data(repeating: 0x11, count: 32), endpoint: nil)!
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "Pending", key: Data(repeating: 0x22, count: 32), endpoint: nil)!
            let wallNowBox = LockedBox<Date>(Date(timeIntervalSince1970: 1_700_000_000))
            let expiresAt = wallNowBox.value.addingTimeInterval(0.08) // 80 ms from start
            let serverStore = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiresAt,
                now: { wallNowBox.value }
            )

            let expiredExp = expectation(description: "Pending expiry fires automatically after reactivation (Subcase A)")
            let expiredRevs = LockedBox<[UUID]>([])
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                wallClock: { wallNowBox.value },
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        expiredRevs.withLock { $0.append(rev) }
                        expiredExp.fulfill()
                    }
                )
            )
            let listener = SignalingListener(
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: MockTransportListenerFactory(),
                clock: clock
            )
            _ = await listener.reconcile(token: 1, port: port)

            // Stop the executor (cancels pendingExpiryTask while keeping pending in store).
            await executor.stop(invalidateIdentity: false, notifyTicketCancellation: false)

            // Reactivate the executor via listener reconcile (still before expiry):
            // `activateListener` synchronously runs `checkPendingExpiryIfNeeded()` and arms the timer.
            let (reactivatedState, _) = await listener.reconcile(token: 2, port: port)
            XCTAssertEqual(reactivatedState, .listening(address: serverIP, index: 11, port: port))

            // Advance wall clock past expiry and wait WITHOUT calling tickPairing() or credentialSummary().
            wallNowBox.withLock { $0 = expiresAt.addingTimeInterval(0.05) }
            await fulfillment(of: [expiredExp], timeout: 10.0)
            XCTAssertEqual(expiredRevs.value, [pendingRev])
            let loaded = try serverStore.load()
            XCTAssertEqual(loaded.active.map(\.revision), [activeRev])
            XCTAssertNil(loaded.pending)
            await listener.stop()
        }

        // Subcase B: Pending expires WHILE executor is stopped -> reactivated via reconcile ->
        // onPendingExpired fires immediately on reactivation without tickPairing()!
        do {
            let activeRev = UUID()
            let pendingRev = UUID()
            let activeRec = PeerRecord(id: idI, revision: activeRev, name: "ActiveB", key: Data(repeating: 0x33, count: 32), endpoint: nil)!
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "PendingB", key: Data(repeating: 0x44, count: 32), endpoint: nil)!
            let wallNowBox = LockedBox<Date>(Date(timeIntervalSince1970: 1_700_001_000))
            let expiresAt = wallNowBox.value.addingTimeInterval(60.0)
            let serverStore = InMemoryPairingStore(
                active: [activeRec],
                pending: pendingRec,
                expiry: expiresAt,
                now: { wallNowBox.value }
            )

            let expiredExp = expectation(description: "Already-expired pending fires immediately on reactivation (Subcase B)")
            let expiredRevs = LockedBox<[UUID]>([])
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                wallClock: { wallNowBox.value },
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        expiredRevs.withLock { $0.append(rev) }
                        expiredExp.fulfill()
                    }
                )
            )
            let listener = SignalingListener(
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: MockTransportListenerFactory(),
                clock: clock
            )
            _ = await listener.reconcile(token: 1, port: port)
            await executor.stop(invalidateIdentity: false, notifyTicketCancellation: false)

            // Wall clock advances past expiry while stopped.
            wallNowBox.withLock { $0 = expiresAt.addingTimeInterval(1.0) }

            // Reactivate via reconcile -> MUST restore & expire pending immediately!
            let (reactivatedState, _) = await listener.reconcile(token: 2, port: port)
            XCTAssertEqual(reactivatedState, .listening(address: serverIP, index: 11, port: port))
            await fulfillment(of: [expiredExp], timeout: 10.0)
            XCTAssertEqual(expiredRevs.value, [pendingRev])
            let loaded = try serverStore.load()
            XCTAssertEqual(loaded.active.map(\.revision), [activeRev])
            XCTAssertNil(loaded.pending)
            await listener.stop()
        }

        // Subcase C: Initial store load failed (needsPendingRestoreFromStore), then executor.stop(),
        // then store recovers, then reactivate -> pending restore & expiry runs automatically!
        do {
            let pendingRev = UUID()
            let pendingRec = PeerRecord(id: idI, revision: pendingRev, name: "PendingC", key: Data(repeating: 0x55, count: 32), endpoint: nil)!
            let wallNowBox = LockedBox<Date>(Date(timeIntervalSince1970: 1_700_002_000))
            let expiresAt = wallNowBox.value.addingTimeInterval(0.05)
            let serverStore = InMemoryPairingStore(
                active: [],
                pending: pendingRec,
                expiry: expiresAt,
                now: { wallNowBox.value }
            )
            serverStore.setLoadFailure(.storageFailure("locked at boot"))

            let expiredExp = expectation(description: "Deferred pending restore expires after reactivation (Subcase C)")
            let executor = CoreCredentialExecutor(
                localID: idR,
                localName: "Mac",
                store: serverStore,
                clock: clock,
                wallClock: { wallNowBox.value },
                pendingExpiryRetryDelayMs: 60_000,
                callbacks: CoreServerCallbacks(
                    onPendingExpired: { rev in
                        if rev == pendingRev {
                            expiredExp.fulfill()
                        }
                    }
                )
            )
            let listener = SignalingListener(
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: MockTransportListenerFactory(),
                clock: clock
            )
            _ = await listener.reconcile(token: 1, port: port)
            await executor.stop(invalidateIdentity: false, notifyTicketCancellation: false)

            // Store recovers while pending is still unexpired; reactivation MUST restore pending
            // expiry tracking immediately instead of waiting for the 60 s retry delay.
            serverStore.setLoadFailure(nil)

            let (reactivatedState, _) = await listener.reconcile(token: 2, port: port)
            XCTAssertEqual(reactivatedState, .listening(address: serverIP, index: 11, port: port))
            wallNowBox.withLock { $0 = expiresAt.addingTimeInterval(0.05) }
            await fulfillment(of: [expiredExp], timeout: 10.0)
            let loaded = try serverStore.load()
            XCTAssertNil(loaded.pending)
            await listener.stop()
        }
    }

    // MARK: - 8. Live BSD Socket E2E Test with Production Core Adapters (macOS)

    #if os(macOS)
    func testLiveBSDSocketPairingAndMaxSDPSessionWithProductionAdapters() async throws {
        let live = try await requireLiveTailscale()
        let liveID = live.identity
        let iface = live.interface
        let testID = live.selfAllowedIdentity

        let clock = ContinuousSignalingClock()
        let livePort: UInt16 = 47_656
        let endpoint = try PairingEndpoint(host: liveID.selfAddress, port: livePort)
        let code = try PairingCode.parse("5555-6666-7777")
        let clientStore = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore()

        let promotedExp = expectation(description: "live BSD pairing promoted")
        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac-Live",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(onPromoted: { _, _ in promotedExp.fulfill() })
        )
        _ = try await executor.issuePairingCode(explicitCode: code)

        let maxOfferSDP = Data(("v=0\r\ns=live\r\n" + String(repeating: "x", count: Timing.maxSDPBytes - 13)).utf8)
        let maxAnswerSDP = Data(("v=0\r\ns=ans\r\n" + String(repeating: "y", count: Timing.maxSDPBytes - 12)).utf8)
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let repliedExp = expectation(description: "live BSD max SDP answer replied")

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 15_000, listenerStartupTimeoutMs: 15_000),
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(testID)),
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, boundary, sdp in
                    XCTAssertEqual(boundary.localInterfaceIndex, iface.index)
                    XCTAssertEqual(sdp, maxOfferSDP)
                    Task {
                        _ = await listenerBox.value?.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: maxAnswerSDP) { _ in .commit }
                    }
                },
                onReplied: { _, _, res in
                    if case .failure(let err) = res { XCTFail("Expected reply success, got \(err)") }
                    repliedExp.fulfill()
                }
            )
        )
        listenerBox.withLock { $0 = listener }
        let (state, _) = await listener.reconcile(token: 1, port: livePort)
        XCTAssertEqual(state, .listening(address: liveID.selfAddress, index: iface.index, port: livePort))

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 15_000, openTimeoutMs: 15_000, negotiationTimeoutMs: 15_000),
            clock: clock
        )
        let pairRes = await client.pair(
            host: liveID.selfAddress,
            port: livePort,
            codec: CoreClientPairingCodec(localID: idI, localName: "iPad-Live", endpoint: endpoint, code: code, store: clientStore, clock: clock)
        )
        guard case .completed(_, let pairBoundary) = pairRes else {
            XCTFail("Expected live BSD pairing completion, got \(pairRes)")
            await listener.stop()
            return
        }
        XCTAssertEqual(pairBoundary.localInterfaceIndex, iface.index)
        await fulfillment(of: [promotedExp], timeout: 15.0)

        let pinnedPeer = try XCTUnwrap(try clientStore.load().active.first)
        guard case .success(let channel) = await client.openSession(
            host: liveID.selfAddress,
            port: livePort,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: pinnedPeer, store: clientStore, clock: clock)
        ) else {
            XCTFail("Expected live BSD openSession success")
            await listener.stop()
            return
        }
        let negRes = await channel.negotiate(session: UUID(), offerSDP: maxOfferSDP)
        await fulfillment(of: [repliedExp], timeout: 15.0)
        XCTAssertEqual(negRes, .success(maxAnswerSDP))

        await listener.stop()
    }

    /// Opt-in live cross-node harness running the PRODUCTION Core adapters (`CoreServerSignalingCodec`,
    /// `CoreCredentialExecutor`, `InMemoryPairingStore`, `BSDTransportListenerFactory`,
    /// `TailscaleCLIIdentityProvider`) driven by `MICLINK_CROSS_NODE_PROD_PORT`.
    func testCrossNodeProductionAdaptersHarness() async throws {
        guard let portStr = ProcessInfo.processInfo.environment["MICLINK_CROSS_NODE_PROD_PORT"],
              let livePort = UInt16(portStr),
              livePort >= Timing.minPort
        else {
            throw XCTSkip("Set MICLINK_CROSS_NODE_PROD_PORT to run the live cross-node production harness")
        }
        _ = try await requireLiveTailscale()

        let logPath = ProcessInfo.processInfo.environment["MICLINK_CROSS_NODE_LOG"]
        let code1Str = ProcessInfo.processInfo.environment["MICLINK_PROD_CODE1"] ?? "0123-4567-89AB"
        let code2Str = ProcessInfo.processInfo.environment["MICLINK_PROD_CODE2"] ?? "ABCD-EFGH-2345"
        let code3Str = ProcessInfo.processInfo.environment["MICLINK_PROD_CODE3"] ?? "7777-8888-9999"

        let logLock = NSLock()
        let writeLog: @Sendable (String) -> Void = { line in
            logLock.lock()
            defer { logLock.unlock() }
            guard let logPath else { return }
            let data = Data((line + "\n").utf8)
            if FileManager.default.fileExists(atPath: logPath),
               let fh = FileHandle(forWritingAtPath: logPath)
            {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                FileManager.default.createFile(atPath: logPath, contents: data)
            }
        }

        let clock = ContinuousSignalingClock()
        let serverStore = InMemoryPairingStore()
        let doneExp = expectation(description: "cross-node production harness finished")
        let fulfilled = LockedBox<Bool>(false)
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let executorBox = LockedBox<CoreCredentialExecutor?>(nil)

        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(
                onStagedPending: { _, rev, _ in
                    writeLog("STAGED_PENDING rev=\(rev.uuidString)")
                },
                onPromoted: { rev, invalidated in
                    writeLog("PROMOTED rev=\(rev.uuidString) invalidated=\(invalidated.count)")
                }
            )
        )
        executorBox.withLock { $0 = executor }
        let code1 = try PairingCode.parse(code1Str)
        let code2 = try PairingCode.parse(code2Str)
        let code3 = try PairingCode.parse(code3Str)
        _ = try await executor.issuePairingCode(explicitCode: code1)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: TailscaleCLIIdentityProvider(),
            interfaceProvider: SystemLocalInterfaceProvider(),
            listenerFactory: BSDTransportListenerFactory(),
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, revision, session, boundary, sdp in
                    let prefix = String(data: sdp.prefix(6), encoding: .utf8) ?? ""
                    let mode: String
                    if prefix == "MAXSDP" {
                        mode = "max"
                    } else if prefix == "ISSUE2" {
                        mode = "issue2"
                    } else if prefix == "ISSUE3" {
                        mode = "issue3"
                    } else if prefix == "QUIT!!" {
                        mode = "quit"
                    } else {
                        mode = "normal"
                    }
                    writeLog("OFFER local=\(boundary.localAddress) remote=\(boundary.remoteAddress) index=\(boundary.localInterfaceIndex) rev=\(revision.uuidString) sdpBytes=\(sdp.count) mode=\(mode)")
                    Task {
                        guard let l = listenerBox.value else { return }
                        if mode == "issue2" {
                            _ = try? await executorBox.value?.issuePairingCode(explicitCode: code2)
                            writeLog("ISSUED_CODE2")
                        } else if mode == "issue3" {
                            _ = try? await executorBox.value?.issuePairingCode(explicitCode: code3)
                            writeLog("ISSUED_CODE3")
                        }
                        let replySDP: Data
                        if mode == "max" {
                            replySDP = Data(("v=0\r\ns=max\r\n" + String(repeating: "M", count: Timing.maxSDPBytes - 12)).utf8)
                        } else {
                            replySDP = Data("v=0\r\ns=prod-ok-\(mode)\r\n".utf8)
                        }
                        let res = await l.commitAnswer(
                            linkID: linkID,
                            ticket: ticket,
                            session: session,
                            sdp: replySDP
                        ) { _ in .commit }
                        if case .success = res {
                            writeLog("REPLIED ok mode=\(mode)")
                        } else {
                            writeLog("REPLIED fail mode=\(mode)")
                        }
                        if mode == "quit" {
                            let shouldFulfill = fulfilled.withLock { done -> Bool in
                                if done { return false }
                                done = true
                                return true
                            }
                            if shouldFulfill { doneExp.fulfill() }
                        }
                    }
                }
            )
        )
        listenerBox.withLock { $0 = listener }

        let (state, _) = await listener.reconcile(token: 1, port: livePort)
        guard case .listening(let address, let index, let boundPort) = state else {
            writeLog("FAILED state=\(state)")
            XCTFail("Failed to bind live production harness: \(state)")
            return
        }
        writeLog("READY address=\(address) index=\(index) port=\(boundPort)")

        await fulfillment(of: [doneExp], timeout: 60.0)
        await listener.stop()
        writeLog("STOPPED")
    }
    #endif
}

private final class PausingFrameCoreServerCodec: AdmissionAuthorityBackedCodec, @unchecked Sendable {
    let inner: CoreServerSignalingCodec
    let pauseFrameType: UInt8
    let onPaused: @Sendable () async -> Void
    let onCompleted: @Sendable () -> Void
    let onAfterAcceptOffer: (@Sendable () async -> Void)?

    var admissionAuthority: any SignalingAdmissionAuthority { inner.admissionAuthority }

    init(
        inner: CoreServerSignalingCodec,
        pauseFrameType: UInt8,
        onPaused: @escaping @Sendable () async -> Void,
        onCompleted: @escaping @Sendable () -> Void,
        onAfterAcceptOffer: (@Sendable () async -> Void)? = nil
    ) {
        self.inner = inner
        self.pauseFrameType = pauseFrameType
        self.onPaused = onPaused
        self.onCompleted = onCompleted
        self.onAfterAcceptOffer = onAfterAcceptOffer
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
        ) else { return nil }
        return PausingServerExchange(
            inner: ex,
            pauseFrameType: pauseFrameType,
            onPaused: onPaused,
            onCompleted: onCompleted,
            onAfterAcceptOffer: onAfterAcceptOffer
        )
    }
}

private final class PausingServerExchange: AuthorityOfferAcceptingExchange, @unchecked Sendable {
    let inner: any ServerSignalingExchange
    let pauseFrameType: UInt8
    let onPaused: @Sendable () async -> Void
    let onCompleted: @Sendable () -> Void
    let onAfterAcceptOffer: (@Sendable () async -> Void)?

    init(
        inner: any ServerSignalingExchange,
        pauseFrameType: UInt8,
        onPaused: @escaping @Sendable () async -> Void,
        onCompleted: @escaping @Sendable () -> Void,
        onAfterAcceptOffer: (@Sendable () async -> Void)? = nil
    ) {
        self.inner = inner
        self.pauseFrameType = pauseFrameType
        self.onPaused = onPaused
        self.onCompleted = onCompleted
        self.onAfterAcceptOffer = onAfterAcceptOffer
    }

    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
        let shouldHook = (frame.rawType == pauseFrameType)
        if shouldHook {
            await onPaused()
        }
        let result = await inner.handleFrame(frame, waitToken: waitToken)
        if shouldHook {
            onCompleted()
        }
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
        let shouldHook = (frame.rawType == pauseFrameType)
        if shouldHook {
            await onPaused()
        }
        let result: AuthorityOfferAction
        if let authorityInner = inner as? (any AuthorityOfferAcceptingExchange) {
            result = await authorityInner.acceptOfferOnAuthority(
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
        if shouldHook {
            if let onAfterAcceptOffer {
                await onAfterAcceptOffer()
            }
            onCompleted()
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

private final class PausingClientPairingCodec: SignalingClientPairingCodec, @unchecked Sendable {
    private let inner: CoreClientPairingCodec
    private let onFirstServerFrame: @Sendable () async -> Void
    private let didPause = LockedBox<Bool>(false)

    init(inner: CoreClientPairingCodec, onFirstServerFrame: @escaping @Sendable () async -> Void) {
        self.inner = inner
        self.onFirstServerFrame = onFirstServerFrame
    }

    func encodePairInit() async -> Result<ClientOutboundFrame, SignalFailure> {
        await inner.encodePairInit()
    }

    func handleServerFrame(_ frame: WireFrame, waitToken: UInt64) async -> ClientPairingAction {
        let first = didPause.withLock { v -> Bool in
            if v { return false }
            v = true
            return true
        }
        if first {
            await onFirstServerFrame()
        }
        return await inner.handleServerFrame(frame, waitToken: waitToken)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        await inner.handleWaitTimeout(waitToken: waitToken, deadlineMs: deadlineMs)
    }
}

private extension Data {
    init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = Self.hexNibble(chars[i]), let lo = Self.hexNibble(chars[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        self = out
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}
