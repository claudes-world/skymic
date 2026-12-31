// SPDX-License-Identifier: MIT

#if os(macOS)
import Darwin
#endif
import Foundation
import MicLinkCore
@testable import MicLinkSignaling
import XCTest

final class SignalingClientTests: XCTestCase {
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

    func testRejectsNonTailscaleTargetsAndZeroPortWithoutOpeningSocket() async {
        let factory = MockTransportClientFactory { _, _, _ in
            XCTFail("Socket must never be created for invalid destinations")
            throw SignalFailure.boundaryViolation
        }
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: factory)
        let codec = FakeClientSessionCodec()

        let invalidTargets: [(String, UInt16)] = [
            ("127.0.0.1", 47611),
            ("192.0.2.16", 47611),
            ("10.0.0.5", 47611),
            ("100.63.255.255", 47611),
            ("100.128.0.0", 47611),
            ("0100.64.10.1", 47611),
            ("100.64.10.1%utun4", 47611),
            ("localhost", 47611),
            ("::1", 47611),
            ("100.64.10.1", 0),
        ]

        for (host, port) in invalidTargets {
            let result = await client.openSession(host: host, port: port, codec: codec)
            switch result {
            case .failure(let err):
                XCTAssertEqual(err, .boundaryViolation, "Expected boundaryViolation for \(host):\(port)")
            case .success:
                XCTFail("Should have rejected \(host):\(port)")
            }
        }
        XCTAssertTrue(factory.requested.value.isEmpty)
    }

    func testFailsClosedWhenNoLocalTailscaleUtunInterfaceExists() async {
        let clock = VirtualSignalingClock()
        let factory = MockTransportClientFactory { _, _, _ in
            XCTFail("Socket must never be opened without a local 100.64.0.0/10 utun interface")
            throw SignalFailure.unavailable
        }
        // Only LAN, loopback, a DOWN utun, and a non-CGNAT utun are present.
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "lo0", index: 1, address: "127.0.0.1", isUpAndRunning: true, isLoopback: true),
            LocalInterfaceAddress(name: "en0", index: 5, address: "192.0.2.16", isUpAndRunning: true, isLoopback: false),
            LocalInterfaceAddress(name: "utun1", index: 8, address: "100.64.0.5", isUpAndRunning: false, isLoopback: false),
            LocalInterfaceAddress(name: "utun2", index: 9, address: "10.8.0.2", isUpAndRunning: true, isLoopback: false),
        ])

        // Missing Tailscale address is transient (continues 400 ms schedule until
        // the open deadline without opening any socket), then expires with .timeout if it never appears.
        let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: factory, clock: clock)
        let sessionDeadlineMs = clock.nowMs() &+ 3_000
        let sessionEntered = LockedBox(false)
        let sessionDone = LockedBox(false)
        let sessionTask = Task {
            sessionEntered.withLock { $0 = true }
            let res = await client.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock)
            )
            sessionDone.withLock { $0 = true }
            return res
        }
        await clock.run(
            until: sessionDeadlineMs &+ 500,
            readyToAdvance: {
                if sessionDone.value { return true }
                guard sessionEntered.value else { return false }
                let now = clock.nowMs()
                if now >= sessionDeadlineMs { return false }
                return clock.hasSleepWaiter(at: sessionDeadlineMs)
            },
            stopWhen: { sessionDone.value }
        )
        if case .failure(let err) = await sessionTask.value {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected .timeout when local Tailscale utun stays absent until deadline")
        }
        XCTAssertEqual(clock.nowMs(), 3_000)

        let pairDeadlineMs = clock.nowMs() &+ 3_000
        let pairEntered = LockedBox(false)
        let pairDone = LockedBox(false)
        let pairTask = Task {
            pairEntered.withLock { $0 = true }
            let res = await client.pair(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientPairingCodec(clock: clock)
            )
            pairDone.withLock { $0 = true }
            return res
        }
        await clock.run(
            until: pairDeadlineMs &+ 500,
            readyToAdvance: {
                if pairDone.value { return true }
                guard pairEntered.value else { return false }
                let now = clock.nowMs()
                if now >= pairDeadlineMs { return false }
                return clock.hasSleepWaiter(at: pairDeadlineMs)
            },
            stopWhen: { pairDone.value }
        )
        let pairResult = await pairTask.value
        XCTAssertEqual(pairResult, .failed(.timeout))
        XCTAssertTrue(factory.requested.value.isEmpty)
    }

    func testRejectsBoundaryViolationWhenConnectedPathMismatches() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
            LocalInterfaceAddress(name: "en0", index: 5, address: "192.0.2.16"),
        ])

        let badBoundaries: [LinkBoundary] = [
            // Non-Tailscale local IP
            LinkBoundary(local: "192.0.2.16", remote: "100.64.10.1", index: 5),
            // Wrong interface index for local IP
            LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 99),
            // Remote IP does not match confirmed destination
            LinkBoundary(local: "100.64.0.10", remote: "100.64.10.2", index: 11),
        ]

        for bad in badBoundaries {
            let conn = MockSignalingConnection(remoteIPv4Hint: bad.remoteAddress, boundaryResult: .success(bad))
            let factory = MockTransportClientFactory { _, _, _ in conn }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: factory)
            let result = await client.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec())
            if case .failure(let err) = result {
                XCTAssertEqual(err, .boundaryViolation)
            } else {
                XCTFail("Expected boundaryViolation for \(bad)")
            }
            XCTAssertTrue(conn.isClosedSnapshot, "Connection must be closed on boundary violation")
        }
    }

    func testEarlierMachineDeadlineWinsOverFiveSecondFrameWait() async {
        let clock = VirtualSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        // Server never sends Challenge -> stalls on readFrame; virtual clock proves 180 ms beats 5 s deterministically.
        let conn = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: clock,
            incomingFrames: []
        )
        let factory = MockTransportClientFactory { _, _, _ in conn }

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 5_000,
                openTimeoutMs: 180,
                negotiationTimeoutMs: 180
            ),
            interfaceProvider: interfaces,
            connectionFactory: factory,
            clock: clock
        )

        let done = LockedBox(false)
        let openTask = clock.spawnTracked {
            let res = await client.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock)
            )
            done.withLock { $0 = true }
            return res
        }
        let settled = await clock.run(until: 5_500, stopWhen: { done.value })
        XCTAssertTrue(settled)
        let result = await openTask.value

        if case .failure(let err) = result {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected .timeout")
        }
        XCTAssertEqual(clock.nowMs(), 180, "Machine deadline (180 ms) must beat 5 s frame wait (nowMs: \(clock.nowMs()))")
        XCTAssertTrue(conn.isClosedSnapshot)
    }

    func testUnexpectedServerFrameTypeRejectedAsMalformed() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        // Server replies with PairResp (0x02) instead of Challenge (0x11)
        let wrongFrame = WireFrame(type: .pairResp, body: Data(repeating: 0, count: 32))
        let conn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.10.1",
            boundaryResult: .success(boundary),
            incomingFrames: [.success(wrongFrame)]
        )
        let factory = MockTransportClientFactory { _, _, _ in conn }
        let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: factory)

        let result = await client.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec())
        if case .failure(let err) = result {
            XCTAssertEqual(err, .malformed)
        } else {
            XCTFail("Expected .malformed on wrong server frame type")
        }
        XCTAssertTrue(conn.isClosedSnapshot)
    }

    func testSessionChannelSingleUseAndClose() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))
        let conn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.10.1",
            boundaryResult: .success(boundary),
            incomingFrames: [.success(challenge)]
        )
        let factory = MockTransportClientFactory { _, _, _ in conn }
        let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: factory)

        let opened = await client.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec())
        guard case .success(let channel) = opened else {
            XCTFail("Expected openSession to succeed")
            return
        }
        XCTAssertEqual(channel.boundary, boundary)

        await channel.close()
        XCTAssertTrue(conn.isClosedSnapshot)

        let afterClose = await channel.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8))
        XCTAssertEqual(afterClose, .failure(.cancelled))
    }

    func testDroppingOpenedChannelWithoutCloseAndAfterCancelledNegotiateClosesConnection() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Subcase A: Dropping an opened idle channel without calling close() or negotiate() MUST close its connection.
        let connDrop = MockSignalingConnection(
            remoteIPv4Hint: "100.64.10.1",
            boundaryResult: .success(boundary),
            incomingFrames: [.success(challenge)]
        )
        let clientDrop = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connDrop }
        )
        do {
            let opened = await clientDrop.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec()
            )
            guard case .success(let channel) = opened else {
                XCTFail("Expected openSession to succeed")
                return
            }
            XCTAssertFalse(connDrop.isClosedSnapshot)
            _ = channel.boundary
            // Drop the only reference to `channel` when leaving scope (without calling close()).
        }
        XCTAssertTrue(connDrop.isClosedSnapshot, "Dropping an idle SignalingSessionChannel must close its connection")

        // Subcase B: Calling negotiate() from an already-cancelled Task while idle MUST close the connection immediately.
        let connCancelled = MockSignalingConnection(
            remoteIPv4Hint: "100.64.10.1",
            boundaryResult: .success(boundary),
            incomingFrames: [.success(challenge)]
        )
        let clientCancelled = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connCancelled }
        )
        guard case .success(let chCancelled) = await clientCancelled.openSession(
            host: "100.64.10.1",
            port: 47611,
            codec: FakeClientSessionCodec()
        ) else {
            XCTFail("Expected openSession to succeed")
            return
        }
        let cancelledTask = Task {
            await Task.yield()
            return await chCancelled.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8))
        }
        cancelledTask.cancel()
        let cancelledOutcome = await cancelledTask.value
        XCTAssertEqual(cancelledOutcome, .failure(.cancelled))
        XCTAssertTrue(connCancelled.isClosedSnapshot, "negotiate() returning early on Task.isCancelled must close the connection")
    }

    func testCloseDuringInFlightNegotiateTerminatesSocketAndRejectsLateCompletions() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Subcase A: close() while negotiate() is suspended waiting on readFrame for Answer.
        // Driven on VirtualSignalingClock so close() proves immediate cancellation at virtual t = 0 without wall-time bounds.
        let vClock = VirtualSignalingClock()
        let connRead = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: vClock,
            incomingFrames: [(delayMs: 0, result: .success(challenge))]
        )
        let clientRead = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 5_000, openTimeoutMs: 5_000, negotiationTimeoutMs: 5_000),
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connRead },
            clock: vClock
        )
        guard case .success(let chRead) = await clientRead.openSession(
            host: "100.64.10.1",
            port: 47611,
            codec: FakeClientSessionCodec(clock: vClock)
        ) else {
            XCTFail("Expected openSession success")
            return
        }

        let negReadTask = Task {
            await chRead.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8))
        }
        let offerSent = await Self.waitUntil(timeoutSeconds: 15.0) {
            connRead.sentFrames.contains { $0.frame.rawType == FrameType.offer.rawValue } && connRead.hasActiveIOWaiter
        }
        XCTAssertTrue(offerSent, "negotiate() must transmit Offer and enter readFrame before close()")
        let closeStartMs = vClock.nowMs()
        await chRead.close()
        let negReadRes = await negReadTask.value

        XCTAssertTrue(connRead.isClosedSnapshot, "close() during negotiate() must close the socket")
        XCTAssertEqual(negReadRes, .failure(.cancelled))
        XCTAssertEqual(vClock.nowMs(), closeStartMs, "close() must cancel in-flight read immediately without waiting for timeout")

        // Subcase B: close() while negotiate() is suspended in encodeOffer -> Offer must NOT be sent.
        let connEncode = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: vClock,
            incomingFrames: [(delayMs: 0, result: .success(challenge))]
        )
        let codecEncode = FakeClientSessionCodec(clock: vClock)
        let encodeEntered = expectation(description: "encodeOffer entered")
        let encodeGate = TestPauseGate()
        codecEncode.encodeOfferHook.withLock {
            $0 = {
                await encodeGate.pause { encodeEntered.fulfill() }
            }
        }
        let clientEncode = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connEncode },
            clock: vClock
        )
        guard case .success(let chEncode) = await clientEncode.openSession(
            host: "100.64.10.1",
            port: 47611,
            codec: codecEncode
        ) else {
            XCTFail("Expected openSession success")
            return
        }
        let negEncodeTask = Task {
            await chEncode.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8))
        }
        await fulfillment(of: [encodeEntered], timeout: 15.0)
        await chEncode.close()
        XCTAssertTrue(connEncode.isClosedSnapshot)
        encodeGate.release()
        let negEncodeRes = await negEncodeTask.value
        XCTAssertEqual(negEncodeRes, .failure(.cancelled))
        XCTAssertFalse(
            connEncode.sentFrames.contains { $0.frame.rawType == FrameType.offer.rawValue },
            "Closed channel must not transmit Offer after encodeOffer completes"
        )

        // Subcase C: close() while negotiate() is suspended in verifyOfferReply -> late Answer must be rejected.
        let session = UUID()
        let answerSDP = Data("v=0\r\ns=late\r\n".utf8)
        var answerBody = Data()
        answerBody.append(bytesFromUUID(session))
        answerBody.append(UInt8((answerSDP.count >> 8) & 0xFF))
        answerBody.append(UInt8(answerSDP.count & 0xFF))
        answerBody.append(answerSDP)
        answerBody.append(Data(repeating: 0xBB, count: 32))
        let answerFrame = WireFrame(type: .answer, body: answerBody)

        let connVerify = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: vClock,
            incomingFrames: [(delayMs: 0, result: .success(challenge)), (delayMs: 0, result: .success(answerFrame))]
        )
        let codecVerify = FakeClientSessionCodec(clock: vClock)
        let verifyEntered = expectation(description: "verifyOfferReply entered")
        let verifyGate = TestPauseGate()
        codecVerify.verifyOfferReplyHook.withLock {
            $0 = {
                await verifyGate.pause { verifyEntered.fulfill() }
            }
        }
        let clientVerify = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connVerify },
            clock: vClock
        )
        guard case .success(let chVerify) = await clientVerify.openSession(
            host: "100.64.10.1",
            port: 47611,
            codec: codecVerify
        ) else {
            XCTFail("Expected openSession success")
            return
        }
        let negVerifyTask = Task {
            await chVerify.negotiate(session: session, offerSDP: Data("v=0\r\n".utf8))
        }
        await fulfillment(of: [verifyEntered], timeout: 15.0)
        await chVerify.close()
        verifyGate.release()
        let negVerifyRes = await negVerifyTask.value
        XCTAssertEqual(negVerifyRes, .failure(.cancelled), "Late verifyOfferReply completion must be rejected after close()")
    }

    func testAbsoluteDeadlineCheckedAfterCodecAwaits() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // 1. Deadline expires during verifyChallenge in openSession (driven on VirtualSignalingClock).
        let clockOpen = VirtualSignalingClock()
        let connOpen = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: clockOpen,
            incomingFrames: [(delayMs: 0, result: .success(challenge))]
        )
        let codecOpen = FakeClientSessionCodec(clock: clockOpen)
        codecOpen.verifyChallengeHook.withLock {
            $0 = { clockOpen.advanceAndFire(to: clockOpen.nowMs() &+ 200) }
        }
        let clientOpen = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 5_000, openTimeoutMs: 100, negotiationTimeoutMs: 100),
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connOpen },
            clock: clockOpen
        )
        let openRes = await clientOpen.openSession(host: "100.64.10.1", port: 47611, codec: codecOpen)
        if case .failure(let err) = openRes {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected .timeout when absolute open deadline expires during verifyChallenge")
        }
        XCTAssertTrue(connOpen.isClosedSnapshot)

        // 2. Deadline expires during verifyOfferReply in negotiate.
        let session = UUID()
        let answerSDP = Data("v=0\r\ns=late\r\n".utf8)
        var answerBody = Data()
        answerBody.append(bytesFromUUID(session))
        answerBody.append(UInt8((answerSDP.count >> 8) & 0xFF))
        answerBody.append(UInt8(answerSDP.count & 0xFF))
        answerBody.append(answerSDP)
        answerBody.append(Data(repeating: 0xBB, count: 32))
        let answerFrame = WireFrame(type: .answer, body: answerBody)

        let clockNeg = VirtualSignalingClock()
        let connNeg = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: clockNeg,
            incomingFrames: [(delayMs: 0, result: .success(challenge)), (delayMs: 0, result: .success(answerFrame))]
        )
        let codecNeg = FakeClientSessionCodec(clock: clockNeg)
        codecNeg.verifyOfferReplyHook.withLock {
            $0 = { clockNeg.advanceAndFire(to: clockNeg.nowMs() &+ 200) }
        }
        let clientNeg = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 5_000, openTimeoutMs: 1_500, negotiationTimeoutMs: 100),
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connNeg },
            clock: clockNeg
        )
        guard case .success(let chNeg) = await clientNeg.openSession(
            host: "100.64.10.1",
            port: 47611,
            codec: codecNeg
        ) else {
            XCTFail("Expected openSession success")
            return
        }
        let negRes = await chNeg.negotiate(session: session, offerSDP: Data("v=0\r\n".utf8), timeoutMs: 100)
        XCTAssertEqual(negRes, .failure(.timeout), "Expected .timeout when absolute deadline expires during verifyOfferReply")
        XCTAssertTrue(connNeg.isClosedSnapshot)
    }

    func testLateClientWriteNeverExtendsFrameWaitDeadline() async {
        let clock = VirtualSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        // Write takes 220 ms; Core FrameWait deadline is 320 ms; no server reply arrives.
        // If read started a fresh 320 ms timer after write, total would be 540 ms.
        // Driven on VirtualSignalingClock, absolute deadline enforcement expires at exact 320 ms and reports wait token 1.
        let conn = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: clock,
            incomingFrames: [],
            writeDelayMs: 220
        )
        let codec = FakeClientSessionCodec(clock: clock, waitTimeoutOverrideMs: 320)
        let client = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 5_000, openTimeoutMs: 5_000, negotiationTimeoutMs: 5_000),
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in conn },
            clock: clock
        )

        let done = LockedBox(false)
        let openTask = clock.spawnTracked {
            let res = await client.openSession(host: "100.64.10.1", port: 47611, codec: codec)
            done.withLock { $0 = true }
            return res
        }
        let settled = await clock.run(until: 1_000, stopWhen: { done.value })
        XCTAssertTrue(settled)
        let res = await openTask.value

        if case .failure(let err) = res {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected .timeout")
        }
        XCTAssertEqual(conn.readTimeoutMsHistory, [100], "Read timeout passed to connection must deduct 220 ms write from 320 ms FrameWait")
        XCTAssertEqual(clock.nowMs(), 320, "Late write (220 ms) must not extend 320 ms Core FrameWait deadline (nowMs: \(clock.nowMs()))")
        XCTAssertEqual(codec.timedOutWaitTokens.value, [1])
    }

    func testLostPairDoneReportsCompletedUnconfirmedWithRevisionAndDistinguishesStorageFailure() async throws {
        let clock = ContinuousSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let endpoint = try PairingEndpoint(host: "100.64.10.1", port: 47611)
        let code = try PairingCode.parse("0123-4567-89AB")

        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let clientStore = InMemoryPairingStore()
        let serverStore = InMemoryPairingStore()
        var responder = PairingResponder(localID: idR, localName: "Mac", store: serverStore)
        _ = try responder.issueCode(nowMs: clock.nowMs(), explicitCode: code)

        // Drive responder synchronously through PairInit -> PairResp and PairConfirmI -> PairConfirmR
        // while injecting a final-write transport failure when client attempts to transmit PairDone!
        let committedRev = UUID()
        let pairingCodec = CoreClientPairingCodec(
            localID: idI,
            localName: "iPad",
            endpoint: endpoint,
            code: code,
            store: clientStore,
            clock: clock,
            newRevision: { committedRev }
        )

        let responderBox = LockedBox<PairingResponder>(responder)
        let exchangeID = UUID()
        let serverWaitToken = LockedBox<UInt64>(0)

        let conn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.10.1",
            boundaryResult: .success(boundary),
            failFinalWriteWith: .unavailable
        )

        // Intercept client writes and feed them into real Core PairingResponder to push authentic PairResp / PairConfirmR.
        let bridgeConn = BridgingPairingConnection(base: conn) { outboundFrame in
            if outboundFrame.rawType == FrameType.pairInit.rawValue {
                let actions = responderBox.withLock { r in
                    r.admitConnection(exchangeID: exchangeID, source: "100.64.0.10", frame: outboundFrame, nowMs: clock.nowMs())
                }
                for action in actions {
                    if case .sendFrame(_, let bytes, let wait) = action,
                       let decoded = try? FrameCodec.decodeSingle(bytes)
                    {
                        serverWaitToken.withLock { $0 = wait.token }
                        conn.pushIncoming(.success(decoded))
                    }
                }
            } else if outboundFrame.rawType == FrameType.pairConfirmI.rawValue {
                let tok = serverWaitToken.value
                let actions = responderBox.withLock { r in
                    r.receiveFrame(exchangeID: exchangeID, waitToken: tok, frame: outboundFrame, nowMs: clock.nowMs(), wallNow: Date())
                }
                for action in actions {
                    if case .sendFrame(_, let bytes, _) = action,
                       let decoded = try? FrameCodec.decodeSingle(bytes)
                    {
                        conn.pushIncoming(.success(decoded))
                    }
                }
            }
        }

        let client = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in bridgeConn },
            clock: clock
        )

        let result = await client.pair(host: "100.64.10.1", port: 47611, codec: pairingCodec)
        XCTAssertEqual(
            result,
            .completedUnconfirmedPairDone(
                revision: committedRev,
                boundary: boundary,
                deliveryFailure: .unavailable
            )
        )

        // Verify local store committed `committedRev` and server store has staged pending record.
        let clientLoaded = try clientStore.load()
        XCTAssertEqual(clientLoaded.active.map(\.revision), [committedRev])
        let serverLoaded = try serverStore.load()
        XCTAssertNotNil(serverLoaded.pending, "Server must have staged pending credential even though PairDone was lost")

        // Verify local storage failure returns .failed(.storageFailed) and preserves prior active record!
        clientStore.failNextWrite(.storageFailure("keychain full"))
        var responder2 = PairingResponder(localID: idR, localName: "Mac", store: InMemoryPairingStore())
        _ = try responder2.issueCode(nowMs: clock.nowMs(), explicitCode: code)
        let responder2Box = LockedBox(responder2)
        let ex2 = UUID()
        let wt2 = LockedBox<UInt64>(0)
        let conn2 = MockSignalingConnection(remoteIPv4Hint: "100.64.10.1", boundaryResult: .success(boundary))
        let bridge2 = BridgingPairingConnection(base: conn2) { outboundFrame in
            if outboundFrame.rawType == FrameType.pairInit.rawValue {
                let actions = responder2Box.withLock { $0.admitConnection(exchangeID: ex2, source: "100.64.0.10", frame: outboundFrame, nowMs: clock.nowMs()) }
                for a in actions {
                    if case .sendFrame(_, let bytes, let wait) = a, let d = try? FrameCodec.decodeSingle(bytes) {
                        wt2.withLock { $0 = wait.token }
                        conn2.pushIncoming(.success(d))
                    }
                }
            } else if outboundFrame.rawType == FrameType.pairConfirmI.rawValue {
                let actions = responder2Box.withLock { $0.receiveFrame(exchangeID: ex2, waitToken: wt2.value, frame: outboundFrame, nowMs: clock.nowMs(), wallNow: Date()) }
                for a in actions {
                    if case .sendFrame(_, let bytes, _) = a, let d = try? FrameCodec.decodeSingle(bytes) {
                        conn2.pushIncoming(.success(d))
                    }
                }
            }
        }
        let codecStorageFail = CoreClientPairingCodec(
            localID: idI,
            localName: "iPad",
            endpoint: endpoint,
            code: code,
            store: clientStore,
            clock: clock
        )
        let client2 = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in bridge2 },
            clock: clock
        )
        let storageFailResult = await client2.pair(host: "100.64.10.1", port: 47611, codec: codecStorageFail)
        XCTAssertEqual(storageFailResult, .failed(.storageFailed))
        XCTAssertEqual(try clientStore.load().active.map(\.revision), [committedRev], "Prior credential must be preserved on storage failure")
    }

    func testCoreClientSessionCodecRejectsAnswerWhenPinnedRevisionReplacedLocally() async throws {
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let key1 = Data(repeating: 0x31, count: 32)
        let key2 = Data(repeating: 0x32, count: 32)
        let rev1 = UUID()
        let rev2 = UUID()

        let peer1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: "100.64.10.1:47611")!
        let peer2 = PeerRecord(id: idR, revision: rev2, name: "Mac", key: key2, endpoint: "100.64.10.1:47611")!
        let clientStore = InMemoryPairingStore(active: [peer1])
        let serverStore = InMemoryPairingStore(active: [PeerRecord(id: idI, revision: rev1, name: "iPad", key: key1, endpoint: nil)!])

        let clientCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: peer1, store: clientStore, clock: clock)
        var server = SessionResponder(localID: idR, store: serverStore)
        _ = server.begin(nowMs: clock.nowMs())

        guard case .success(let helloOut) = await clientCodec.encodeHello() else {
            XCTFail("Expected encodeHello success")
            return
        }
        guard case .sendChallenge(let chBytes, _) = server.receiveHello(helloOut.frame, nowMs: clock.nowMs(), wallNow: Date()),
              let chFrame = try? FrameCodec.decodeSingle(chBytes)
        else {
            XCTFail("Expected Challenge")
            return
        }
        guard case .success = await clientCodec.verifyChallenge(chFrame, waitToken: helloOut.wait.token) else {
            XCTFail("Expected verifyChallenge success")
            return
        }

        let sessionID = UUID()
        guard case .success(let offerOut) = await clientCodec.encodeOffer(session: sessionID, sdp: Data("v=0\r\n".utf8)) else {
            XCTFail("Expected encodeOffer success")
            return
        }
        guard case .admitted = server.receiveOffer(offerOut.frame, nowMs: clock.nowMs(), wallNow: Date()),
              case .sendAnswer(let ansBytes) = server.commitAnswer(sdp: Data("v=0\r\ns=ok\r\n".utf8)),
              let ansFrame = try? FrameCodec.decodeSingle(ansBytes)
        else {
            XCTFail("Expected Answer")
            return
        }

        // Replace local credential rev1 -> rev2 BEFORE client verifies Answer!
        try clientStore.replaceLocal(peer2)
        let replyRes = await clientCodec.verifyOfferReply(ansFrame, waitToken: offerOut.wait.token)
        XCTAssertEqual(replyRes, .failure(.cancelled), "Answer for superseded pinned revision must not be accepted")
    }

    func testCoreClientSessionCodecProductionStoreInitializerFailsClosedOnReplaceForgetAndLoadError() async throws {
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let key1 = Data(repeating: 0x31, count: 32)
        let key2 = Data(repeating: 0x32, count: 32)
        let rev1 = UUID()
        let rev2 = UUID()

        let peer1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: "100.64.10.1:47611")!
        let peer2 = PeerRecord(id: idR, revision: rev2, name: "Mac", key: key2, endpoint: "100.64.10.1:47611")!
        let serverPeer1 = PeerRecord(id: idI, revision: rev1, name: "iPad", key: key1, endpoint: nil)!

        func runFullNegotiation(
            clientStore: InMemoryPairingStore,
            makeCodec: () -> CoreClientSessionCodec,
            mutateBeforeNegotiate: @escaping () throws -> Void
        ) async throws -> Result<Data, SignalFailure> {
            let serverStore = InMemoryPairingStore(active: [serverPeer1])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let listenerFactory = MockTransportListenerFactory()
            let listenerBox = LockedBox<SignalingListener?>(nil)
            let listener = SignalingListener(
                codec: CoreServerSignalingCodec(executor: executor),
                identityProvider: StubIdentityProvider(
                    defaultResponse: .success(TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.0.10"])!)
                ),
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.10.1"),
                ]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        Task {
                            _ = await listenerBox.value?.commitAnswer(
                                linkID: linkID,
                                ticket: ticket,
                                session: session,
                                sdp: Data("v=0\r\ns=ans\r\n".utf8)
                            ) { _ in .commit }
                        }
                    }
                )
            )
            listenerBox.withLock { $0 = listener }
            _ = await listener.reconcile(token: 1, port: 47611)
            let mockListener = listenerFactory.created.value[0]

            let clientBoundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 12)
            let serverBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.0.10", index: 11)
            let client = SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: 12, address: "100.64.0.10"),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
                    mockListener.accept(pair.server)
                    return pair.client
                },
                clock: clock
            )

            let openRes = await client.openSession(host: "100.64.10.1", port: 47611, codec: makeCodec())
            switch openRes {
            case .failure(let err):
                await listener.stop()
                return .failure(err)
            case .success(let channel):
                try mutateBeforeNegotiate()
                let negRes = await channel.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offer\r\n".utf8))
                await listener.stop()
                return negRes
            }
        }

        // Subcase A: Production `init(localID:pinnedPeer:store:)` (no callback) fails closed when replaced before negotiate.
        let storeA = InMemoryPairingStore(active: [peer1])
        let resA = try await runFullNegotiation(
            clientStore: storeA,
            makeCodec: { CoreClientSessionCodec(localID: idI, pinnedPeer: peer1, store: storeA, clock: clock) },
            mutateBeforeNegotiate: { try storeA.replaceLocal(peer2) }
        )
        XCTAssertEqual(resA, .failure(.cancelled), "Replaced credential must fail closed without explicit callback")

        // Subcase B: Production `init(localID:pinnedPeer:store:)` fails closed before Hello when forgotten locally.
        let storeB = InMemoryPairingStore(active: [peer1])
        _ = try storeB.remove(revision: rev1, clearPending: true)
        let resB = try await runFullNegotiation(
            clientStore: storeB,
            makeCodec: { CoreClientSessionCodec(localID: idI, pinnedPeer: peer1, store: storeB, clock: clock) },
            mutateBeforeNegotiate: {}
        )
        XCTAssertEqual(resB, .failure(.cancelled), "Forgotten credential must fail closed before Hello")

        // Subcase C: Production `init(localID:pinnedPeer:store:)` fails closed when store.load() throws at every phase.
        do {
            let storeC = InMemoryPairingStore(active: [peer1])
            let codecC = CoreClientSessionCodec(localID: idI, pinnedPeer: peer1, store: storeC, clock: clock)
            var server = SessionResponder(localID: idR, store: InMemoryPairingStore(active: [serverPeer1]))
            _ = server.begin(nowMs: clock.nowMs())

            guard case .success(let helloOut) = await codecC.encodeHello(),
                  case .sendChallenge(let chBytes, _) = server.receiveHello(helloOut.frame, nowMs: clock.nowMs(), wallNow: Date()),
                  let chFrame = try? FrameCodec.decodeSingle(chBytes)
            else {
                XCTFail("Expected Hello -> Challenge setup")
                return
            }

            // Store unreadable during verifyChallenge -> fail closed!
            storeC.setLoadFailure(.storageFailure("keychain locked"))
            let chRes = await codecC.verifyChallenge(chFrame, waitToken: helloOut.wait.token)
            if case .failure(let err) = chRes {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected verifyChallenge to fail closed when store load fails")
            }

            // Fresh codec: store unreadable during encodeOffer -> fail closed!
            storeC.setLoadFailure(nil)
            let codecC2 = CoreClientSessionCodec(localID: idI, pinnedPeer: peer1, store: storeC, clock: clock)
            var server2 = SessionResponder(localID: idR, store: InMemoryPairingStore(active: [serverPeer1]))
            _ = server2.begin(nowMs: clock.nowMs())
            guard case .success(let hello2) = await codecC2.encodeHello(),
                  case .sendChallenge(let chBytes2, _) = server2.receiveHello(hello2.frame, nowMs: clock.nowMs(), wallNow: Date()),
                  let chFrame2 = try? FrameCodec.decodeSingle(chBytes2),
                  case .success = await codecC2.verifyChallenge(chFrame2, waitToken: hello2.wait.token)
            else {
                XCTFail("Expected Challenge setup 2")
                return
            }
            storeC.setLoadFailure(.storageFailure("keychain locked"))
            let offerRes = await codecC2.encodeOffer(session: UUID(), sdp: Data("v=0\r\n".utf8))
            if case .failure(let err) = offerRes {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected encodeOffer to fail closed when store load fails")
            }
        }

        // Subcase D: Supplying BOTH store and isRevisionCurrent must require BOTH to confirm the revision
        // (a stale callback returning true cannot bypass a replaced store).
        let storeD = InMemoryPairingStore(active: [peer1])
        let resD = try await runFullNegotiation(
            clientStore: storeD,
            makeCodec: {
                CoreClientSessionCodec(
                    localID: idI,
                    pinnedPeer: peer1,
                    store: storeD,
                    isRevisionCurrent: { _ in true },
                    clock: clock
                )
            },
            mutateBeforeNegotiate: { try storeD.replaceLocal(peer2) }
        )
        XCTAssertEqual(resD, .failure(.cancelled), "Store replacement must fail closed even when callback returns true")
    }

    // MARK: - Staggered Parallel TCP Connect Tests

    func testParallelConnectFirstSYNLostAndLateLoserClosed() async throws {
        let clock = VirtualSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Attempt 0 simulates a lost SYN whose manual connect resolves LATE after Attempt 1 already won.
        let conn0 = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .manual(ignoreCloseBeforeResume: true),
            clock: clock
        )
        let conn1 = VirtualConnectConnection(
            index: 1,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: clock,
            incomingFrames: [(delayMs: 0, result: .success(challenge))]
        )
        let connections = [conn0, conn1]
        let idxBox = LockedBox<Int>(0)
        let launchTimes = LockedBox<[UInt64]>([])
        let factory = MockTransportClientFactory(fullMaker: { _, _, _, _, _ in
            launchTimes.withLock { $0.append(clock.nowMs()) }
            let i = idxBox.withLock { v -> Int in
                let cur = v
                v += 1
                return cur
            }
            return connections[i]
        })

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(), // 3000 ms open, 400 ms stagger, 3 max parallel
            interfaceProvider: interfaces,
            connectionFactory: factory,
            clock: clock
        )

        let done = LockedBox(false)
        let openTask = clock.spawnTracked {
            let res = await client.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec(clock: clock))
            done.withLock { $0 = true }
            return res
        }
        let settled = await clock.run(until: 3_500, stopWhen: { done.value })
        XCTAssertTrue(settled)
        let opened = await openTask.value
        guard case .success(let channel) = opened else {
            XCTFail("Expected openSession to succeed on 2nd attempt after 1st SYN lost, got \(opened)")
            return
        }
        XCTAssertEqual(channel.boundary, boundary)

        // Exactly 2 attempts started with identical interface binding and exact 400 ms spacing; 3rd never started.
        let reqs = factory.requested.value
        XCTAssertEqual(reqs.count, 2, "Only 2 connect attempts should start when 2nd wins")
        XCTAssertEqual(reqs[0].local, "100.64.0.10")
        XCTAssertEqual(reqs[0].interfaceName, "utun4")
        XCTAssertEqual(reqs[0].interfaceIndex, 11)
        XCTAssertEqual(reqs[1].local, reqs[0].local)
        XCTAssertEqual(reqs[1].interfaceName, reqs[0].interfaceName)
        XCTAssertEqual(reqs[1].interfaceIndex, reqs[0].interfaceIndex)

        XCTAssertNotNil(conn0.startedAtMs)
        XCTAssertNotNil(conn1.startedAtMs)
        let times = launchTimes.value
        XCTAssertEqual(times, [0, 400], "2nd connect must start at exact 400 ms after 1st (actual: \(times))")

        // Losing attempt 0 was closed immediately and received no Hello; Hello was sent only on attempt 1.
        XCTAssertTrue(conn0.isClosedSnapshot)
        XCTAssertEqual(conn0.closeCount, 1)
        XCTAssertTrue(conn0.sentFrames.isEmpty)
        XCTAssertEqual(conn1.sentFrames.map(\.frame.rawType), [FrameType.hello.rawValue])

        // Simulate attempt 0 connecting LATE after attempt 1 already won -> must be closed again immediately!
        conn0.resolveConnect(.success(boundary))
        let lateClosed = await Self.waitUntil(timeoutSeconds: 15.0) { conn0.closeCount >= 2 }
        XCTAssertTrue(lateClosed, "Late-connecting losing socket must be closed immediately")
        XCTAssertGreaterThanOrEqual(conn0.closeCount, 2, "Late-connecting losing socket must be closed immediately")
        XCTAssertTrue(conn0.sentFrames.isEmpty)
        XCTAssertFalse(conn1.isClosedSnapshot, "Winning channel socket must remain open")
        await channel.close()

        // Verify Pairing uses the exact same staggered connect step when 1st SYN is lost!
        let pairClock = VirtualSignalingClock()
        let pairConn0 = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .hangUntilClosed,
            clock: pairClock
        )
        let pairConn1 = VirtualConnectConnection(
            index: 1,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: pairClock,
            incomingFrames: [
                (delayMs: 0, result: .success(WireFrame(type: .pairResp, body: Data(repeating: 0x22, count: 64)))),
                (delayMs: 0, result: .success(WireFrame(type: .pairConfirmR, body: Data(repeating: 0x44, count: 64)))),
            ]
        )
        let pairIdx = LockedBox<Int>(0)
        let pairCreatedAt = LockedBox<[UInt64]>([])
        let pairClient = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in
                pairCreatedAt.withLock { $0.append(pairClock.nowMs()) }
                let i = pairIdx.withLock { v -> Int in let cur = v; v += 1; return cur }
                return i == 0 ? pairConn0 : pairConn1
            },
            clock: pairClock
        )
        let pairCodec = FakeClientPairingCodec(clock: pairClock)
        let pairDone = LockedBox(false)
        let pairTask = pairClock.spawnTracked {
            let res = await pairClient.pair(host: "100.64.10.1", port: 47611, codec: pairCodec)
            pairDone.withLock { $0 = true }
            return res
        }
        let pairSettled = await pairClock.run(until: 3_500, stopWhen: { pairDone.value })
        XCTAssertTrue(pairSettled)
        let pairResult = await pairTask.value
        XCTAssertEqual(pairResult, .completed(revision: pairCodec.committedRevision, boundary: boundary))
        XCTAssertEqual(pairCreatedAt.value, [0, 400])
        XCTAssertTrue(pairConn0.isClosedSnapshot)
        XCTAssertTrue(pairConn0.sentFrames.isEmpty)
        XCTAssertNotNil(pairConn0.startedAtMs)
        XCTAssertNotNil(pairConn1.startedAtMs)
    }

    func testParallelConnectFirstTwoSYNsLostThirdWins() async throws {
        let clock = VirtualSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        let conn0 = VirtualConnectConnection(index: 0, remoteIPv4Hint: "100.64.10.1", plan: .hangUntilClosed, clock: clock)
        let conn1 = VirtualConnectConnection(index: 1, remoteIPv4Hint: "100.64.10.1", plan: .hangUntilClosed, clock: clock)
        let conn2 = VirtualConnectConnection(
            index: 2,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: clock,
            incomingFrames: [(delayMs: 0, result: .success(challenge))]
        )
        let conns = [conn0, conn1, conn2]
        let idxBox = LockedBox<Int>(0)
        let launchTimes = LockedBox<[UInt64]>([])
        let factory = MockTransportClientFactory { _, _, _ in
            launchTimes.withLock { $0.append(clock.nowMs()) }
            let i = idxBox.withLock { v -> Int in let cur = v; v += 1; return cur }
            return conns[i]
        }

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(), // 3000 ms open, 400 ms stagger, 3 max parallel
            interfaceProvider: interfaces,
            connectionFactory: factory,
            clock: clock
        )
        let done = LockedBox(false)
        let openTask = clock.spawnTracked {
            let res = await client.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec(clock: clock))
            done.withLock { $0 = true }
            return res
        }
        let settled = await clock.run(until: 3_500, stopWhen: { done.value })
        XCTAssertTrue(settled)
        let opened = await openTask.value
        guard case .success(let channel) = opened else {
            XCTFail("Expected openSession to succeed on 3rd attempt, got \(opened)")
            return
        }
        XCTAssertEqual(factory.requested.value.count, 3)

        let times = launchTimes.value
        XCTAssertEqual(times, [0, 400, 800])
        XCTAssertNotNil(conn0.startedAtMs)
        XCTAssertNotNil(conn1.startedAtMs)
        XCTAssertNotNil(conn2.startedAtMs)

        XCTAssertTrue(conn0.isClosedSnapshot, "1st losing socket must be closed immediately")
        XCTAssertTrue(conn1.isClosedSnapshot, "2nd losing socket must be closed immediately")
        XCTAssertTrue(conn0.sentFrames.isEmpty)
        XCTAssertTrue(conn1.sentFrames.isEmpty)
        XCTAssertEqual(conn2.sentFrames.map(\.frame.rawType), [FrameType.hello.rawValue])
        await channel.close()
    }

    func testParallelConnectAllThreeSYNsLostExpiresAtOpenDeadline() async throws {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])

        // Default configuration: 3000 ms open timeout, 400 ms stagger, max 3 open at a time,
        // no connect in the last 400 ms (launches at 0, 400, 800, 1200, 1600, 2000, 2400 ms).
        // Driven on VirtualSignalingClock so exact launch counts and timestamps are speed-independent.
        let clock = VirtualSignalingClock()
        let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
            VirtualConnectConnection(
                index: index,
                remoteIPv4Hint: "100.64.10.1",
                plan: .hangUntilClosed,
                clock: clock,
                onStartEntered: onStart,
                onFirstClose: onClose
            )
        }
        let client = SignalingClient(
            configuration: SignalingClientConfiguration(),
            interfaceProvider: interfaces,
            connectionFactory: transport,
            clock: clock
        )

        let done = LockedBox(false)
        let openTask = Task {
            let res = await client.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock)
            )
            done.withLock { $0 = true }
            return res
        }
        let settled = await clock.run(
            until: 3_500,
            pendingCount: { transport.pendingStarts },
            stopWhen: { done.value }
        )
        XCTAssertTrue(settled)
        let result = await openTask.value

        if case .failure(let err) = result {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected .timeout when all SYNs are lost")
        }
        XCTAssertEqual(clock.nowMs(), 3_000, "Default open deadline must be 3000 ms")
        XCTAssertEqual(
            transport.launchTimes,
            [0, 400, 800, 1_200, 1_600, 2_000, 2_400],
            "The client must launch 7 connects at 400 ms spacing before the last 400 ms of 3000 ms"
        )
        XCTAssertLessThanOrEqual(transport.maxConcurrentOpen, Timing.senderMaxParallelConnects)
        XCTAssertTrue(transport.connections.allSatisfy { $0.isClosedSnapshot }, "All lost sockets must be closed at deadline")

        // Verify Pairing also stops before the final stagger tail and fails with .timeout.
        let pairClock = VirtualSignalingClock()
        let pairTransport = VirtualNetworkTransport(clock: pairClock) { index, _, onStart, onClose in
            VirtualConnectConnection(
                index: index,
                remoteIPv4Hint: "100.64.10.1",
                plan: .hangUntilClosed,
                clock: pairClock,
                onStartEntered: onStart,
                onFirstClose: onClose
            )
        }
        let pairClient = SignalingClient(
            configuration: SignalingClientConfiguration(openTimeoutMs: 1_000, connectStaggerMs: 250, maxParallelConnects: 3),
            interfaceProvider: interfaces,
            connectionFactory: pairTransport,
            clock: pairClock
        )
        let pairDone = LockedBox(false)
        let pairTask = Task {
            let res = await pairClient.pair(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientPairingCodec(clock: pairClock)
            )
            pairDone.withLock { $0 = true }
            return res
        }
        let pairSettled = await pairClock.run(
            until: 1_500,
            pendingCount: { pairTransport.pendingStarts },
            stopWhen: { pairDone.value }
        )
        XCTAssertTrue(pairSettled)
        let pairRes = await pairTask.value
        XCTAssertEqual(pairRes, .failed(.timeout))
        XCTAssertEqual(pairClock.nowMs(), 1_000)
        XCTAssertEqual(pairTransport.launchTimes, [0, 250, 500])
        XCTAssertTrue(pairTransport.connections.allSatisfy { $0.isClosedSnapshot })
    }

    func testParallelConnectLateWinnerAfterCloseDuringOpenAndPair() async throws {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)

        // Subcase A: handle.close() while 2 attempts are in flight -> ends both immediately,
        // prevents 3rd attempt, and closes any late winner that connects after close().
        // Driven on VirtualSignalingClock so there is no 200 ms race before attempt #2 or wall-time bound on close().
        let clockA = VirtualSignalingClock()
        let started0 = expectation(description: "attempt 0 started")
        let started1 = expectation(description: "attempt 1 started")
        let conn0 = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .manual(ignoreCloseBeforeResume: true),
            clock: clockA,
            onStartEntered: { started0.fulfill() }
        )
        let conn1 = VirtualConnectConnection(
            index: 1,
            remoteIPv4Hint: "100.64.10.1",
            plan: .manual(ignoreCloseBeforeResume: true),
            clock: clockA,
            onStartEntered: { started1.fulfill() }
        )
        let createdA = LockedBox<[VirtualConnectConnection]>([])
        let factoryA = MockTransportClientFactory { _, _, _ in
            let idx = createdA.withLock { list -> Int in
                let i = list.count
                list.append(i == 0 ? conn0 : conn1)
                return i
            }
            if idx >= 2 {
                XCTFail("3rd attempt must not start after close()")
            }
            return idx == 0 ? conn0 : conn1
        }
        let clientA = SignalingClient(
            configuration: SignalingClientConfiguration(openTimeoutMs: 3_000, connectStaggerMs: 200, maxParallelConnects: 3),
            interfaceProvider: interfaces,
            connectionFactory: factoryA,
            clock: clockA
        )
        let handle = SignalingOpenHandle()
        let doneA = LockedBox(false)
        let openTask = clockA.spawnTracked {
            let res = await clientA.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clockA),
                handle: handle
            )
            doneA.withLock { $0 = true }
            return res
        }
        let settledA = await clockA.run(until: 200, stopWhen: { doneA.value })
        XCTAssertTrue(settledA)
        await fulfillment(of: [started0, started1], timeout: 15.0)

        let closeStartMs = clockA.nowMs()
        handle.close()
        let openRes = await openTask.value

        if case .failure(let err) = openRes {
            XCTAssertEqual(err, .cancelled)
        } else {
            XCTFail("Expected .cancelled when close() is called during open step")
        }
        XCTAssertEqual(clockA.nowMs(), closeStartMs, "close() must end openSession immediately without advancing virtual time")
        XCTAssertEqual(createdA.value.count, 2, "No new connect attempts may start after close()")
        XCTAssertTrue(conn0.isClosedSnapshot)
        XCTAssertTrue(conn1.isClosedSnapshot)
        XCTAssertEqual(conn0.closeCount, 1)
        XCTAssertEqual(conn1.closeCount, 1)

        // Late winners connect AFTER close() -> MUST be closed immediately and NEVER transmit Hello!
        conn0.resolveConnect(.success(boundary))
        conn1.resolveConnect(.success(boundary))
        let lateWinnersClosed = await Self.waitUntil(timeoutSeconds: 15.0) {
            conn0.closeCount >= 2 && conn1.closeCount >= 2
        }
        XCTAssertTrue(lateWinnersClosed, "Late winners after close() must be closed immediately")
        XCTAssertGreaterThanOrEqual(conn0.closeCount, 2, "Late winner 0 after close() must be closed immediately")
        XCTAssertGreaterThanOrEqual(conn1.closeCount, 2, "Late winner 1 after close() must be closed immediately")
        XCTAssertTrue(conn0.sentFrames.isEmpty)
        XCTAssertTrue(conn1.sentFrames.isEmpty)

        // Subcase B: client.close() ends an in-flight openSession, closes a late winner, and rejects subsequent opens.
        let clockB = VirtualSignalingClock()
        let startedB = expectation(description: "client.close attempt started")
        let connB = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .manual(ignoreCloseBeforeResume: true),
            clock: clockB,
            onStartEntered: { startedB.fulfill() }
        )
        let factoryB = MockTransportClientFactory { _, _, _ in connB }
        let clientB = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: factoryB,
            clock: clockB
        )
        let taskB = Task {
            await clientB.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec(clock: clockB))
        }
        await fulfillment(of: [startedB], timeout: 15.0)
        clientB.close()
        let resB = await taskB.value
        if case .failure(let err) = resB {
            XCTAssertEqual(err, .cancelled)
        } else {
            XCTFail("Expected .cancelled from client.close()")
        }
        connB.resolveConnect(.success(boundary))
        let lateBClosed = await Self.waitUntil(timeoutSeconds: 15.0) { connB.closeCount >= 2 }
        XCTAssertTrue(lateBClosed)
        XCTAssertGreaterThanOrEqual(connB.closeCount, 2)
        XCTAssertTrue(connB.sentFrames.isEmpty)

        let afterClientClosed = await clientB.openSession(
            host: "100.64.10.1",
            port: 47611,
            codec: FakeClientSessionCodec(clock: clockB)
        )
        if case .failure(let err) = afterClientClosed {
            XCTAssertEqual(err, .cancelled)
        } else {
            XCTFail("Closed client must reject subsequent openSession calls")
        }
        XCTAssertEqual(factoryB.requested.value.count, 1, "Closed client must not open any new sockets")

        // Subcase C: handle.close() during pair() ends pending connect and closes late winner without sending PairInit.
        let clockC = VirtualSignalingClock()
        let startedPair = expectation(description: "pair connect started")
        let connPair = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .manual(ignoreCloseBeforeResume: true),
            clock: clockC,
            onStartEntered: { startedPair.fulfill() }
        )
        let pairHandle = SignalingOpenHandle()
        let pairClient = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connPair },
            clock: clockC
        )
        let pairTask = Task {
            await pairClient.pair(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientPairingCodec(clock: clockC),
                handle: pairHandle
            )
        }
        await fulfillment(of: [startedPair], timeout: 15.0)
        pairHandle.close()
        let pairRes = await pairTask.value
        XCTAssertEqual(pairRes, .failed(.cancelled))
        connPair.resolveConnect(.success(boundary))
        let latePairClosed = await Self.waitUntil(timeoutSeconds: 15.0) { connPair.closeCount >= 2 }
        XCTAssertTrue(latePairClosed)
        XCTAssertGreaterThanOrEqual(connPair.closeCount, 2)
        XCTAssertTrue(connPair.sentFrames.isEmpty)

        // Subcase D: handle.close() after TCP connected while awaiting Challenge closes winning socket immediately.
        let clockD = VirtualSignalingClock()
        let helloSent = expectation(description: "Hello sent before close")
        let connChallenge = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: clockD,
            incomingFrames: [], // Server never sends Challenge
            onWriteEntered: { frame in
                if frame.rawType == FrameType.hello.rawValue {
                    helloSent.fulfill()
                }
            }
        )
        let chHandle = SignalingOpenHandle()
        let chClient = SignalingClient(
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in connChallenge },
            clock: clockD
        )
        let chTask = Task {
            await chClient.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clockD),
                handle: chHandle
            )
        }
        await fulfillment(of: [helloSent], timeout: 15.0)
        chHandle.close()
        let chRes = await chTask.value
        if case .failure(let err) = chRes {
            XCTAssertEqual(err, .cancelled)
        } else {
            XCTFail("Expected .cancelled when closed while awaiting Challenge")
        }
        XCTAssertTrue(connChallenge.isClosedSnapshot)
    }

    func testParallelConnectRefusalNotHiddenAndKeepsStaggerSpacing() async throws {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Subcase A: Immediate refusals report .unavailable once 3 were refused
        // (at 0, 400, 800 ms) without waiting for a 4th attempt or the 3000 ms deadline.
        let vClockA = VirtualSignalingClock()
        let launchTimesA = LockedBox<[UInt64]>([])
        let factoryA = MockTransportClientFactory { _, _, _ in
            launchTimesA.withLock { $0.append(vClockA.nowMs()) }
            return VirtualConnectConnection(
                index: launchTimesA.value.count - 1,
                remoteIPv4Hint: "100.64.10.1",
                plan: .immediateConnect(.refused),
                clock: vClockA
            )
        }
        let clientA = SignalingClient(
            configuration: SignalingClientConfiguration(), // 3000 ms deadline, 400 ms stagger
            interfaceProvider: interfaces,
            connectionFactory: factoryA,
            clock: vClockA
        )
        let doneA = LockedBox(false)
        let taskA = vClockA.spawnTracked {
            let res = await clientA.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec(clock: vClockA))
            doneA.withLock { $0 = true }
            return res
        }
        let settledA = await vClockA.run(until: 3_500, stopWhen: { doneA.value })
        XCTAssertTrue(settledA)
        let resA = await taskA.value
        if case .failure(let err) = resA {
            XCTAssertEqual(err, .unavailable)
        } else {
            XCTFail("Expected .unavailable once 3 connects were refused")
        }
        XCTAssertEqual(factoryA.requested.value.count, 3, "Must report refusal once 3 of 3 were refused (no 4th attempt)")
        XCTAssertEqual(vClockA.nowMs(), 800, "3 staggered refusals at 0/400/800 ms must report at exact 800 ms")
        XCTAssertEqual(launchTimesA.value, [0, 400, 800])

        // Same 3-refusal reporting for pair().
        let startPairMs = vClockA.nowMs()
        let donePair = LockedBox(false)
        let taskPair = vClockA.spawnTracked {
            let res = await clientA.pair(host: "100.64.10.1", port: 47611, codec: FakeClientPairingCodec(clock: vClockA))
            donePair.withLock { $0 = true }
            return res
        }
        let settledPair = await vClockA.run(until: startPairMs &+ 3_500, stopWhen: { donePair.value })
        XCTAssertTrue(settledPair)
        let pairRefuse = await taskPair.value
        XCTAssertEqual(pairRefuse, .failed(.unavailable))
        XCTAssertEqual(vClockA.nowMs() - startPairMs, 800)

        // Subcase B: Attempt 0 SYN lost (hanging), Attempt 1 (at 400 ms) refused -> NOT all started refused;
        // must keep the 400 ms spacing before starting Attempt 2 (at 800 ms), which then connects!
        let vClockB = VirtualSignalingClock()
        let connB0 = VirtualConnectConnection(index: 0, remoteIPv4Hint: "100.64.10.1", plan: .hangUntilClosed, clock: vClockB)
        let connB1 = VirtualConnectConnection(index: 1, remoteIPv4Hint: "100.64.10.1", plan: .immediateConnect(.refused), clock: vClockB)
        let connB2 = VirtualConnectConnection(
            index: 2,
            remoteIPv4Hint: "100.64.10.1",
            plan: .immediate(.success(boundary)),
            clock: vClockB,
            incomingFrames: [(delayMs: 0, result: .success(challenge))]
        )
        let connsB = [connB0, connB1, connB2]
        let idxB = LockedBox<Int>(0)
        let launchTimesB = LockedBox<[UInt64]>([])
        let clientB = SignalingClient(
            configuration: SignalingClientConfiguration(), // 400 ms stagger
            interfaceProvider: interfaces,
            connectionFactory: MockTransportClientFactory { _, _, _ in
                launchTimesB.withLock { $0.append(vClockB.nowMs()) }
                let i = idxB.withLock { v -> Int in let cur = v; v += 1; return cur }
                return connsB[i]
            },
            clock: vClockB
        )
        let doneB = LockedBox(false)
        let taskB = vClockB.spawnTracked {
            let res = await clientB.openSession(host: "100.64.10.1", port: 47611, codec: FakeClientSessionCodec(clock: vClockB))
            doneB.withLock { $0 = true }
            return res
        }
        let settledB = await vClockB.run(until: 3_500, stopWhen: { doneB.value })
        XCTAssertTrue(settledB)
        let resB = await taskB.value
        guard case .success(let chB) = resB else {
            XCTFail("Expected Attempt 2 to succeed after Attempt 0 lost and Attempt 1 refused, got \(resB)")
            return
        }
        XCTAssertEqual(launchTimesB.value, [0, 400, 800])
        XCTAssertNotNil(connB0.startedAtMs)
        XCTAssertNotNil(connB1.startedAtMs)
        XCTAssertNotNil(connB2.startedAtMs)
        XCTAssertTrue(connB0.isClosedSnapshot)
        XCTAssertTrue(connB1.isClosedSnapshot)
        await chB.close()

        // Subcase C: Attempt 0 slow refusal (950 ms) + Attempt 1 (at 400 ms) immediate refusal
        // + Attempt 2 (at 800 ms) immediate refusal -> at 950 ms ALL 3 started attempts are refused;
        // report refusal immediately WITHOUT waiting for Attempt 3 (1200 ms) or the 3000 ms deadline!
        let vClockC = VirtualSignalingClock()
        let transportC = VirtualNetworkTransport(clock: vClockC) { index, _, onStart, onClose in
            let plan: VirtualConnectConnection.ConnectPlan = (index == 0)
                ? .afterDelayConnect(950, .refused)
                : .immediateConnect(.refused)
            return VirtualConnectConnection(
                index: index,
                remoteIPv4Hint: "100.64.10.1",
                plan: plan,
                clock: vClockC,
                onStartEntered: onStart,
                onFirstClose: onClose
            )
        }
        let clientC = SignalingClient(
            configuration: SignalingClientConfiguration(), // 3000 ms deadline, 400 ms stagger
            interfaceProvider: interfaces,
            connectionFactory: transportC,
            clock: vClockC
        )
        let doneC = LockedBox(false)
        let taskC = vClockC.spawnTracked {
            let res = await clientC.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: vClockC)
            )
            doneC.withLock { $0 = true }
            return res
        }
        let settledC = await vClockC.run(
            until: 3_500,
            pendingCount: { transportC.pendingStarts },
            stopWhen: { doneC.value }
        )
        XCTAssertTrue(settledC)
        let resC = await taskC.value
        if case .failure(let err) = resC {
            XCTAssertEqual(err, .unavailable)
        } else {
            XCTFail("Expected .unavailable once all 3 started attempts were refused")
        }
        XCTAssertEqual(transportC.launchTimes, [0, 400, 800], "Attempt 3 must not start once attempts 0, 1, and 2 are all refused")
        XCTAssertEqual(vClockC.nowMs(), 950, "Must report all-refused immediately at 950 ms before Attempt 3 slot (1200 ms) and deadline (3000 ms)")
    }

    func testParallelConnectSingleAbsoluteDeadlineCoversConnectAndChallenge() async throws {
        let clock = VirtualSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)

        // Single open deadline = 1000 ms, stagger = 400 ms, frame wait = 5000 ms.
        // Attempt 0 hangs (SYN lost).
        // Attempt 1 starts at 400 ms and connects after 300 ms (at t = 700 ms).
        // Server stalls Challenge -> MUST time out at t = 1000 ms (300 ms remaining), NOT 1700 ms or 5700 ms!
        let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
            let plan: VirtualConnectConnection.ConnectPlan = (index == 1)
                ? .afterDelayMs(300, .success(boundary))
                : .hangUntilClosed
            return VirtualConnectConnection(
                index: index,
                remoteIPv4Hint: "100.64.10.1",
                plan: plan,
                clock: clock,
                incomingFrames: [], // Never sends Challenge
                onStartEntered: onStart,
                onFirstClose: onClose
            )
        }
        let codec = FakeClientSessionCodec(clock: clock, waitTimeoutOverrideMs: 5_000)
        let client = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 5_000,
                openTimeoutMs: 1_000,
                negotiationTimeoutMs: 2_500,
                connectStaggerMs: 400,
                maxParallelConnects: 3
            ),
            interfaceProvider: interfaces,
            connectionFactory: transport,
            clock: clock
        )

        let done = LockedBox(false)
        let openTask = Task {
            let res = await client.openSession(host: "100.64.10.1", port: 47611, codec: codec)
            done.withLock { $0 = true }
            return res
        }
        let settled = await clock.run(
            until: 6_000,
            pendingCount: { transport.pendingStarts },
            stopWhen: { done.value }
        )
        XCTAssertTrue(settled)
        let result = await openTask.value

        if case .failure(let err) = result {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected .timeout when single absolute deadline expires waiting for Challenge")
        }
        XCTAssertEqual(transport.launchTimes, [0, 400], "Attempt 2 must not start after Attempt 1 connected at 700 ms")
        XCTAssertEqual(clock.nowMs(), 1_000, "One absolute deadline must cover both connecting and Challenge")
        let conns = transport.connections
        XCTAssertEqual(conns.count, 2)
        XCTAssertTrue(conns[0].isClosedSnapshot)
        XCTAssertTrue(conns[1].isClosedSnapshot)
        XCTAssertEqual(conns[1].sentFrames.map(\.frame.rawType), [FrameType.hello.rawValue])
        XCTAssertEqual(codec.timedOutWaitTokens.value, [1])
    }

    // MARK: - Virtual-Time Staggered Connect Tests

    func testVirtualTimeNetworkReturnsAt1000_1900_2300_2550Ms() async throws {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Helper running one openSession in virtual time where any connect launched at `t >= networkReturnMs`
        // connects after `connectRttMs` and receives Challenge after `challengeRttMs`; earlier connects lose their SYN.
        func runNetworkReturnCase(
            networkReturnMs: UInt64,
            connectRttMs: UInt64 = 50,
            challengeRttMs: UInt64 = 50,
            expectedLaunches: [UInt64],
            expectedWinnerIndex: Int?,
            expectedFinishMs: UInt64
        ) async {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
                let plan: VirtualConnectConnection.ConnectPlan
                let frames: [(delayMs: UInt64, result: Result<WireFrame, SignalFailure>)]
                if launchMs >= networkReturnMs {
                    plan = .afterDelayMs(connectRttMs, .success(boundary))
                    frames = [(delayMs: challengeRttMs, result: .success(challenge))]
                } else {
                    plan = .hangUntilClosed
                    frames = []
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: plan,
                    clock: clock,
                    incomingFrames: frames,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }

            let client = SignalingClient(
                configuration: SignalingClientConfiguration(), // 3000 ms open, 400 ms stagger, max 3 open
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            await clock.run(
                until: 3_500,
                pendingCount: { transport.pendingStarts },
                stopWhen: { done.value }
            )
            let result = await openTask.value

            XCTAssertEqual(
                transport.launchTimes,
                expectedLaunches,
                "Unexpected connect launch times for networkReturnMs=\(networkReturnMs)"
            )
            XCTAssertLessThanOrEqual(
                transport.maxConcurrentOpen,
                Timing.senderMaxParallelConnects,
                "Never more than 3 open sockets for networkReturnMs=\(networkReturnMs)"
            )
            XCTAssertEqual(
                clock.nowMs(),
                expectedFinishMs,
                "Unexpected virtual completion time for networkReturnMs=\(networkReturnMs)"
            )

            if let winnerIdx = expectedWinnerIndex {
                guard case .success(let channel) = result else {
                    XCTFail("Expected success for networkReturnMs=\(networkReturnMs), got \(result)")
                    return
                }
                XCTAssertEqual(channel.boundary, boundary)
                let conns = transport.connections
                for conn in conns {
                    if conn.index == winnerIdx {
                        XCTAssertFalse(conn.isClosedSnapshot, "Winning socket #\(winnerIdx) must remain open")
                        XCTAssertEqual(conn.sentFrames.map(\.frame.rawType), [FrameType.hello.rawValue])
                    } else {
                        XCTAssertTrue(conn.isClosedSnapshot, "Non-winning socket #\(conn.index) must be closed")
                        XCTAssertTrue(conn.sentFrames.isEmpty, "Non-winning socket #\(conn.index) must never send Hello")
                    }
                }
                await channel.close()
                XCTAssertEqual(transport.openCount, 0)
            } else {
                if case .failure(let err) = result {
                    XCTAssertEqual(err, .timeout, "Expected .timeout for networkReturnMs=\(networkReturnMs)")
                } else {
                    XCTFail("Expected .timeout for networkReturnMs=\(networkReturnMs), got \(result)")
                }
                XCTAssertEqual(transport.openCount, 0, "All sockets must be closed at deadline")
                XCTAssertTrue(transport.connections.allSatisfy { $0.isClosedSnapshot && $0.sentFrames.isEmpty })
            }
        }

        // 1. Network returns at 1000 ms -> connect #3 at 1200 ms (evicting #0 first) wins at 1300 ms!
        await runNetworkReturnCase(
            networkReturnMs: 1_000,
            expectedLaunches: [0, 400, 800, 1_200],
            expectedWinnerIndex: 3,
            expectedFinishMs: 1_300
        )

        // 2. Network returns at 1900 ms -> connect #5 at 2000 ms (evicting #0, #1, #2) wins at 2100 ms!
        await runNetworkReturnCase(
            networkReturnMs: 1_900,
            expectedLaunches: [0, 400, 800, 1_200, 1_600, 2_000],
            expectedWinnerIndex: 5,
            expectedFinishMs: 2_100
        )

        // 3. Network returns at 2300 ms -> connect #6 at 2400 ms (last allowed slot) wins at 2500 ms!
        await runNetworkReturnCase(
            networkReturnMs: 2_300,
            expectedLaunches: [0, 400, 800, 1_200, 1_600, 2_000, 2_400],
            expectedWinnerIndex: 6,
            expectedFinishMs: 2_500
        )

        // 4a. Network returns at 2550 ms (clean SYN drop, no retransmit) ->
        //     last connect started at 2400 ms; NO connect starts at 2600 or 2800 ms (last 400 ms),
        //     so open expires at 3000 ms with 7 total launches and max 3 open.
        await runNetworkReturnCase(
            networkReturnMs: 2_550,
            expectedLaunches: [0, 400, 800, 1_200, 1_600, 2_000, 2_400],
            expectedWinnerIndex: nil,
            expectedFinishMs: 3_000
        )

        // 4b. Network returns at 2550 ms WITH 1-second SYN retransmission on still-open socket #4 (launched 1600 ms):
        //     #4 retransmits at 2600 ms (>= 2550 ms) and with 250 ms RTT connects at 2850 ms; because NO #7
        //     starts at 2800 ms (last 400 ms), #4 is NOT evicted at 2800 ms and completes Challenge at 2950 ms!
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
                // Socket #4 (launched at 1600 ms) connects via its 1000 ms SYN retransmit (2600 ms) + 250 ms RTT = 2850 ms
                // (delay 1250 ms from launch at 1600 ms).
                let plan: VirtualConnectConnection.ConnectPlan
                let frames: [(delayMs: UInt64, result: Result<WireFrame, SignalFailure>)]
                if index == 4 && launchMs == 1_600 {
                    plan = .afterDelayMs(1_250, .success(boundary))
                    frames = [(delayMs: 100, result: .success(challenge))]
                } else {
                    plan = .hangUntilClosed
                    frames = []
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: plan,
                    clock: clock,
                    incomingFrames: frames,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            let res = await openTask.value

            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200, 1_600, 2_000, 2_400])
            XCTAssertEqual(transport.maxConcurrentOpen, 3)
            XCTAssertEqual(clock.nowMs(), 2_950)
            guard case .success(let ch) = res else {
                XCTFail("Expected still-open #4 to survive 2800 ms (no launch in last 400 ms) and win at 2950 ms, got \(res)")
                return
            }
            XCTAssertFalse(transport.connections[4].isClosedSnapshot)
            XCTAssertTrue(transport.connections[5].isClosedSnapshot)
            XCTAssertTrue(transport.connections[6].isClosedSnapshot)
            await ch.close()
            XCTAssertEqual(transport.openCount, 0)
        }

        // 5. Single 3000 ms deadline covers BOTH connecting and Challenge:
        //    #6 (launched at 2400 ms) connects at 2700 ms, sends Hello at 2700 ms, and Challenge is delayed
        //    400 ms (would arrive at 3100 ms > 3000 ms) -> MUST time out at exact virtual t = 3000 ms!
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
                if launchMs == 2_400 {
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayMs(300, .success(boundary)),
                        clock: clock,
                        incomingFrames: [(delayMs: 400, result: .success(challenge))],
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .timeout)
            } else {
                XCTFail("Expected .timeout when Challenge exceeds the single 3000 ms open deadline")
            }
            XCTAssertEqual(clock.nowMs(), 3_000)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200, 1_600, 2_000, 2_400])
            XCTAssertEqual(transport.maxConcurrentOpen, 3)
            XCTAssertEqual(transport.openCount, 0)
            XCTAssertEqual(transport.connections[6].sentFrames.map(\.frame.rawType), [FrameType.hello.rawValue])
        }

        // 6. Verify pair() shares the exact same staggered TCP connect behavior (network returns at 2300 ms and 2550 ms).
        for (returnMs, expectSuccess) in [(UInt64(2_300), true), (UInt64(2_550), false)] {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
                if launchMs >= returnMs {
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayMs(50, .success(boundary)),
                        clock: clock,
                        incomingFrames: [
                            (delayMs: 25, result: .success(WireFrame(type: .pairResp, body: Data(repeating: 0x22, count: 64)))),
                            (delayMs: 25, result: .success(WireFrame(type: .pairConfirmR, body: Data(repeating: 0x44, count: 64)))),
                        ],
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let codec = FakeClientPairingCodec(clock: clock)
            let done = LockedBox(false)
            let pairTask = Task {
                let res = await client.pair(host: "100.64.10.1", port: 47611, codec: codec)
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            let pairRes = await pairTask.value

            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200, 1_600, 2_000, 2_400])
            XCTAssertEqual(transport.maxConcurrentOpen, 3)
            XCTAssertEqual(transport.openCount, 0)
            if expectSuccess {
                XCTAssertEqual(pairRes, .completed(revision: codec.committedRevision, boundary: boundary))
            } else {
                XCTAssertEqual(pairRes, .failed(.timeout))
                XCTAssertEqual(clock.nowMs(), 3_000)
            }
        }
    }

    func testVirtualTimeNeverMoreThanThreeOpenSocketsAndEvictsOldestFirst() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Subcase A: Full 3000 ms run where every SYN hangs -> exact open/close sequence proving
        // oldest unfinished socket is closed BEFORE each 4th..7th socket opens, and open count never exceeds 3.
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            let res = await openTask.value
            if case .failure(let err) = res {
                XCTAssertEqual(err, .timeout)
            } else {
                XCTFail("Expected .timeout")
            }

            XCTAssertEqual(transport.maxConcurrentOpen, 3, "Open socket count must NEVER exceed 3")
            XCTAssertEqual(transport.openCount, 0)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200, 1_600, 2_000, 2_400])

            let expectedPrefix: [VirtualSocketEvent] = [
                .open(index: 0, atMs: 0, openCountAfter: 1),
                .open(index: 1, atMs: 400, openCountAfter: 2),
                .open(index: 2, atMs: 800, openCountAfter: 3),
                .close(index: 0, atMs: 1_200, openCountAfter: 2),
                .open(index: 3, atMs: 1_200, openCountAfter: 3),
                .close(index: 1, atMs: 1_600, openCountAfter: 2),
                .open(index: 4, atMs: 1_600, openCountAfter: 3),
                .close(index: 2, atMs: 2_000, openCountAfter: 2),
                .open(index: 5, atMs: 2_000, openCountAfter: 3),
                .close(index: 3, atMs: 2_400, openCountAfter: 2),
                .open(index: 6, atMs: 2_400, openCountAfter: 3),
            ]
            XCTAssertEqual(Array(transport.events.prefix(expectedPrefix.count)), expectedPrefix)

            // Remaining 3 closes at deadline (t = 3000) cover sockets 4, 5, 6 in any order.
            let tailEvents = Array(transport.events.dropFirst(expectedPrefix.count))
            XCTAssertEqual(tailEvents.count, 3)
            var closedAtDeadline = Set<Int>()
            for ev in tailEvents {
                if case .close(let idx, let atMs, _) = ev {
                    XCTAssertEqual(atMs, 3_000)
                    closedAtDeadline.insert(idx)
                } else {
                    XCTFail("Expected only close events at deadline, got \(ev)")
                }
            }
            XCTAssertEqual(closedAtDeadline, [4, 5, 6])
        }

        // Subcase B: An earlier refusal frees a slot so eviction waits until 3 sockets are ACTUALLY open.
        // #0 hangs (0), #1 refused (400), #2 hangs (800), #3 hangs (1200 -> only 2 open, so #0 stays!),
        // #4 hangs (1600 -> 3 open {0,2,3}, so #0 evicted!), #5 connects (2000 -> 3 open {2,3,4}, so #2 evicted!).
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                let plan: VirtualConnectConnection.ConnectPlan
                let frames: [(delayMs: UInt64, result: Result<WireFrame, SignalFailure>)]
                switch index {
                case 1:
                    plan = .immediateConnect(.refused)
                    frames = []
                case 5:
                    plan = .afterDelayMs(20, .success(boundary))
                    frames = [(delayMs: 20, result: .success(challenge))]
                default:
                    plan = .hangUntilClosed
                    frames = []
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: plan,
                    clock: clock,
                    incomingFrames: frames,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected #5 to win")
                return
            }

            XCTAssertEqual(transport.maxConcurrentOpen, 3)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200, 1_600, 2_000])
            // Verify #0 was NOT closed at 1200, and WAS closed at 1600 right before #4 opened;
            // #2 was closed at 2000 right before #5 opened.
            let expectedPreWin: [VirtualSocketEvent] = [
                .open(index: 0, atMs: 0, openCountAfter: 1),
                .open(index: 1, atMs: 400, openCountAfter: 2),
                .close(index: 1, atMs: 400, openCountAfter: 1),
                .open(index: 2, atMs: 800, openCountAfter: 2),
                .open(index: 3, atMs: 1_200, openCountAfter: 3),
                .close(index: 0, atMs: 1_600, openCountAfter: 2),
                .open(index: 4, atMs: 1_600, openCountAfter: 3),
                .close(index: 2, atMs: 2_000, openCountAfter: 2),
                .open(index: 5, atMs: 2_000, openCountAfter: 3),
            ]
            XCTAssertEqual(Array(transport.events.prefix(expectedPreWin.count)), expectedPreWin)
            await ch.close()
            XCTAssertEqual(transport.openCount, 0)
        }
    }

    func testVirtualTimeClosedOldestConnectsLateAndHasNoEffect() async {
        let clock = VirtualSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Sockets 0, 1, 2 use manual(ignoreCloseBeforeResume: true) so we can inject late outcomes
        // AFTER each one has been closed as the oldest unfinished socket!
        let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
            let plan: VirtualConnectConnection.ConnectPlan
            let frames: [(delayMs: UInt64, result: Result<WireFrame, SignalFailure>)]
            switch index {
            case 0, 1, 2:
                plan = .manual(ignoreCloseBeforeResume: true)
                frames = []
            case 5:
                plan = .afterDelayMs(50, .success(boundary))
                frames = [(delayMs: 50, result: .success(challenge))]
            default:
                plan = .hangUntilClosed
                frames = []
            }
            return VirtualConnectConnection(
                index: index,
                remoteIPv4Hint: "100.64.10.1",
                plan: plan,
                clock: clock,
                incomingFrames: frames,
                onStartEntered: onStart,
                onFirstClose: onClose
            )
        }

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(),
            interfaceProvider: interfaces,
            connectionFactory: transport,
            clock: clock
        )
        let done = LockedBox(false)
        let openTask = Task {
            let res = await client.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock)
            )
            done.withLock { $0 = true }
            return res
        }

        // Advance to t = 1350 ms: launches at 0, 400, 800, 1200; #0 has been closed as oldest!
        await clock.run(until: 1_350, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
        XCTAssertFalse(done.value)
        XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200])
        XCTAssertEqual(transport.maxConcurrentOpen, 3)
        let conn0 = transport.connections[0]
        XCTAssertTrue(conn0.isClosedSnapshot)
        XCTAssertEqual(conn0.closeCount, 1)

        // Evicted #0 connects LATE with .success(boundary) at t = 1350 ms -> MUST be closed again and have ZERO effect!
        conn0.resolveConnect(.success(boundary))
        await clock.waitUntil { conn0.closeCount >= 2 }
        await clock.settle(isDone: { done.value }, pendingCount: { transport.pendingStarts })
        XCTAssertFalse(done.value, "Late connect on closed oldest socket must NOT resolve openSession")
        XCTAssertGreaterThanOrEqual(conn0.closeCount, 2, "Late connect on evicted socket must be closed immediately")
        XCTAssertTrue(conn0.sentFrames.isEmpty, "Evicted socket must never send Hello")
        XCTAssertFalse(transport.connections[1].isClosedSnapshot)
        XCTAssertFalse(transport.connections[2].isClosedSnapshot)
        XCTAssertFalse(transport.connections[3].isClosedSnapshot)

        // Advance to t = 1650 ms: #1 evicted at 1600 ms when #4 starts.
        // Inject a late .boundaryViolation on evicted #1 -> MUST have NO effect!
        await clock.run(until: 1_650, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
        let conn1 = transport.connections[1]
        XCTAssertTrue(conn1.isClosedSnapshot)
        conn1.resolveConnect(.failure(.boundaryViolation))
        await clock.waitUntil { conn1.closeCount >= 2 }
        await clock.settle(isDone: { done.value }, pendingCount: { transport.pendingStarts })
        XCTAssertFalse(done.value, "Late boundaryViolation from evicted socket must have NO effect")

        // Advance to t = 2020 ms: #2 evicted at 2000 ms when #5 starts (#5 connects at 2050 ms).
        // Inject a late .unavailable on evicted #2 -> MUST have NO effect!
        await clock.run(until: 2_020, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
        let conn2 = transport.connections[2]
        XCTAssertTrue(conn2.isClosedSnapshot)
        conn2.resolveConnect(.failure(.unavailable))
        await clock.waitUntil { conn2.closeCount >= 2 }
        await clock.settle(isDone: { done.value }, pendingCount: { transport.pendingStarts })
        XCTAssertFalse(done.value)

        // Run to completion: #5 connects at 2050 ms and receives Challenge at 2100 ms!
        await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
        let result = await openTask.value
        guard case .success(let channel) = result else {
            XCTFail("Expected #5 to win unaffected by late outcomes from evicted sockets, got \(result)")
            return
        }
        XCTAssertEqual(clock.nowMs(), 2_100)
        XCTAssertEqual(transport.maxConcurrentOpen, 3)
        XCTAssertFalse(transport.connections[5].isClosedSnapshot)
        XCTAssertEqual(transport.connections[5].sentFrames.map(\.frame.rawType), [FrameType.hello.rawValue])
        XCTAssertTrue(transport.connections[3].isClosedSnapshot)
        XCTAssertTrue(transport.connections[4].isClosedSnapshot)
        await channel.close()
        XCTAssertEqual(transport.openCount, 0)
    }

    func testVirtualTimeCloseAtEveryStage() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Stage 0: handle already closed before openSession starts -> 0 sockets opened.
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let handle = SignalingOpenHandle()
            handle.close()
            let res = await client.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock),
                handle: handle
            )
            if case .failure(let err) = res {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected .cancelled for pre-closed handle")
            }
            XCTAssertTrue(transport.connections.isEmpty)
        }

        // Stages 1..5: close() during connect phase at:
        //   200 ms (1 open), 600 ms (2 open), 1000 ms (3 open pre-eviction),
        //   1800 ms (3 open post-eviction, #0 and #1 already evicted),
        //   2700 ms (last 400 ms after stagger finished, #4/#5/#6 open).
        let connectStages: [(closeAtMs: UInt64, expectedLaunches: Int)] = [
            (200, 1),
            (600, 2),
            (1_000, 3),
            (1_800, 5),
            (2_700, 7),
        ]
        for stage in connectStages {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .manual(ignoreCloseBeforeResume: true),
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let handle = SignalingOpenHandle()
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock),
                    handle: handle
                )
                done.withLock { $0 = true }
                return res
            }

            await clock.run(until: stage.closeAtMs, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "Should still be in flight at \(stage.closeAtMs) ms")
            XCTAssertEqual(transport.connections.count, stage.expectedLaunches, "Launch count at \(stage.closeAtMs) ms")
            XCTAssertLessThanOrEqual(transport.maxConcurrentOpen, 3)

            handle.close()
            let res = await openTask.value
            if case .failure(let err) = res {
                XCTAssertEqual(err, .cancelled, "Expected .cancelled when closed at \(stage.closeAtMs) ms")
            } else {
                XCTFail("Expected .cancelled at \(stage.closeAtMs) ms")
            }
            XCTAssertEqual(clock.nowMs(), stage.closeAtMs, "close() must resolve immediately without advancing virtual time")
            XCTAssertEqual(transport.openCount, 0)
            XCTAssertTrue(transport.connections.allSatisfy { $0.isClosedSnapshot })

            // Advance clock past 3000 ms to ensure no stray staggered connect starts after close().
            await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { false })
            XCTAssertEqual(transport.connections.count, stage.expectedLaunches, "No new connects may start after close() at \(stage.closeAtMs) ms")

            // Deliver late .success(boundary) on EVERY socket -> each must be closed again with no frames sent!
            let closeCountsBeforeLate = transport.connections.map(\.closeCount)
            for conn in transport.connections {
                conn.resolveConnect(.success(boundary))
            }
            await clock.waitUntil {
                zip(transport.connections, closeCountsBeforeLate).allSatisfy { $0.closeCount > $1 }
            }
            XCTAssertTrue(transport.connections.allSatisfy { $0.sentFrames.isEmpty })
        }

        // Stage 6: close() during encodeHello() (after TCP connected) -> winning socket closed, 0 frames sent.
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediate(.success(boundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 0, result: .success(challenge))],
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let encodeGate = TestPauseGate()
            let codec = HookedHelloClientSessionCodec(clock: clock) {
                await encodeGate.pause()
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let handle = SignalingOpenHandle()
            let openTask = Task {
                await client.openSession(host: "100.64.10.1", port: 47611, codec: codec, handle: handle)
            }
            await clock.waitUntil { encodeGate.isEntered }
            handle.close()
            XCTAssertEqual(transport.openCount, 0, "Winning socket must close synchronously on handle.close() during encodeHello")
            encodeGate.release()
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected .cancelled during encodeHello")
            }
            XCTAssertTrue(transport.connections[0].sentFrames.isEmpty)
        }

        // Stage 7: close() while writeFrame(Hello) is suspended in flight.
        do {
            let clock = VirtualSignalingClock()
            let writeStarted = LockedBox(false)
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediate(.success(boundary)),
                    clock: clock,
                    holdWriteManual: true,
                    onStartEntered: onStart,
                    onFirstClose: onClose,
                    onWriteEntered: { _ in writeStarted.withLock { $0 = true } }
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let handle = SignalingOpenHandle()
            let openTask = Task {
                await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock),
                    handle: handle
                )
            }
            await clock.waitUntil { writeStarted.value }
            handle.close()
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected .cancelled during writeFrame(Hello)")
            }
            XCTAssertEqual(transport.openCount, 0)
        }

        // Stage 8: close() while waiting for Challenge (readFrame) after Hello was sent.
        do {
            let clock = VirtualSignalingClock()
            let readStarted = LockedBox(false)
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediate(.success(boundary)),
                    clock: clock,
                    incomingFrames: [], // Challenge never arrives
                    onStartEntered: onStart,
                    onFirstClose: onClose,
                    onReadEntered: { readStarted.withLock { $0 = true } }
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let handle = SignalingOpenHandle()
            let openTask = Task {
                await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock),
                    handle: handle
                )
            }
            await clock.waitUntil { readStarted.value }
            handle.close()
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected .cancelled while awaiting Challenge")
            }
            XCTAssertEqual(transport.openCount, 0)
            XCTAssertEqual(transport.connections[0].sentFrames.map(\.frame.rawType), [FrameType.hello.rawValue])
        }

        // Stage 9: close() while verifyChallenge() is suspended after Challenge arrived.
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediate(.success(boundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 0, result: .success(challenge))],
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let verifyGate = TestPauseGate()
            let codec = FakeClientSessionCodec(clock: clock)
            codec.verifyChallengeHook.withLock {
                $0 = {
                    await verifyGate.pause()
                }
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let handle = SignalingOpenHandle()
            let openTask = Task {
                await client.openSession(host: "100.64.10.1", port: 47611, codec: codec, handle: handle)
            }
            await clock.waitUntil { verifyGate.isEntered }
            handle.close()
            XCTAssertEqual(transport.openCount, 0)
            verifyGate.release()
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected .cancelled during verifyChallenge")
            }
        }

        // Stage 10: client.close() during sliding-window connect + rejects future openSession.
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 1_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertEqual(transport.connections.count, 4)
            client.close()
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Expected .cancelled from client.close()")
            }
            XCTAssertEqual(transport.openCount, 0)

            let second = await client.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock)
            )
            if case .failure(let err) = second {
                XCTAssertEqual(err, .cancelled)
            } else {
                XCTFail("Closed client must reject subsequent openSession")
            }
            XCTAssertEqual(transport.connections.count, 4)
        }

        // Stage 11: pair() closed mid-sliding-window and closed awaiting PairResp.
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let handle = SignalingOpenHandle()
            let done = LockedBox(false)
            let pairTask = Task {
                let res = await client.pair(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientPairingCodec(clock: clock),
                    handle: handle
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 1_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertEqual(transport.connections.count, 4)
            handle.close()
            let pairRes1 = await pairTask.value
            XCTAssertEqual(pairRes1, .failed(.cancelled))
            XCTAssertEqual(transport.openCount, 0)
        }
        do {
            let clock = VirtualSignalingClock()
            let readEntered = LockedBox(false)
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediate(.success(boundary)),
                    clock: clock,
                    incomingFrames: [],
                    onStartEntered: onStart,
                    onFirstClose: onClose,
                    onReadEntered: { readEntered.withLock { $0 = true } }
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let handle = SignalingOpenHandle()
            let pairTask = Task {
                await client.pair(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientPairingCodec(clock: clock),
                    handle: handle
                )
            }
            await clock.waitUntil { readEntered.value }
            handle.close()
            let pairRes2 = await pairTask.value
            XCTAssertEqual(pairRes2, .failed(.cancelled))
            XCTAssertEqual(transport.openCount, 0)
        }
    }

    func testVirtualTimeRefusals() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Subcase A: 3 immediate refusals at 0, 400, 800 ms -> reports .unavailable at exact t = 800 ms
        // (never earlier after 1 or 2 refusals, never starts a 4th connect, never waits for 3000 ms).
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediateConnect(.refused),
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            // At t = 200 ms (after 1st refusal): must still be running!
            await clock.run(until: 200, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "Must NOT report refusal after only 1 refusal")
            XCTAssertEqual(transport.launchTimes, [0])

            // At t = 600 ms (after 2nd refusal): must still be running!
            await clock.run(until: 600, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "Must NOT report refusal after only 2 refusals")
            XCTAssertEqual(transport.launchTimes, [0, 400])

            // At t = 800 ms (3rd refusal): reports .unavailable immediately!
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .unavailable)
            } else {
                XCTFail("Expected .unavailable once 3 of 3 were refused")
            }
            XCTAssertEqual(clock.nowMs(), 800)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800])
            XCTAssertEqual(transport.openCount, 0)
        }

        // Subcase B: First 2 refused (0, 400 ms), 3rd connects (800 ms) -> succeeds!
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                if index < 2 {
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .immediateConnect(.refused),
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .afterDelayMs(30, .success(boundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 30, result: .success(challenge))],
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected 3rd connect to succeed after 2 transient refusals")
                return
            }
            XCTAssertEqual(clock.nowMs(), 860)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800])
            await ch.close()
        }

        // Subcase C: 3 slow refusals (#0 refused at 950 ms, #1 at 500 ms, #2 at 850 ms) ->
        // reports .unavailable at exact t = 950 ms before #3 (1200 ms).
        do {
            let clock = VirtualSignalingClock()
            let delays: [UInt64] = [950, 100, 50]
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .afterDelayConnect(delays[index], .refused),
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .unavailable)
            } else {
                XCTFail("Expected .unavailable when 3rd slow refusal completes")
            }
            XCTAssertEqual(clock.nowMs(), 950)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800])
            XCTAssertEqual(transport.openCount, 0)
        }

        // Subcase 4a: #0 hangs, #1/#2/#3 refused (3 refusals, NOT every connect so far!) ->
        // does NOT report refusal at 1200 ms; #4 at 1600 ms connects and wins!
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                switch index {
                case 0:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .hangUntilClosed,
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                case 1, 2, 3:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .immediateConnect(.refused),
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                default:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayMs(25, .success(boundary)),
                        clock: clock,
                        incomingFrames: [(delayMs: 25, result: .success(challenge))],
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 1_400, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "3 refusals with #0 still hanging must NOT abort openSession")
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200])

            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected #4 to win at 1650 ms")
                return
            }
            XCTAssertEqual(clock.nowMs(), 1_650)
            XCTAssertTrue(transport.connections[0].isClosedSnapshot)
            await ch.close()
        }

        // Subcase 4b: #0 hangs until t = 1400 ms then gets refused after #1/#2/#3 were already refused ->
        // at t = 1400 ms ALL 4 of 4 were refused (>= 3), so reports .unavailable at 1400 ms (before #4 at 1600 ms)!
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: index == 0 ? .afterDelayConnect(1_400, .refused) : .immediateConnect(.refused),
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .unavailable)
            } else {
                XCTFail("Expected .unavailable once #0 is also refused (4 of 4)")
            }
            XCTAssertEqual(clock.nowMs(), 1_400)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200])
        }

        // Subcase 4c: #0 hangs to deadline while #1..#6 are all refused -> NOT every connect was refused,
        // so reports .timeout at 3000 ms (not .unavailable).
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: index == 0 ? .hangUntilClosed : .immediateConnect(.refused),
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .timeout)
            } else {
                XCTFail("Expected .timeout when #0 was never refused")
            }
            XCTAssertEqual(clock.nowMs(), 3_000)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200, 1_600, 2_000, 2_400])
            XCTAssertEqual(transport.openCount, 0)
        }

        // Subcase E: #0 evicted (NOT refused) at 1200 ms, then #1..#5 all refused -> NOT every connect so far
        // was refused (#0 was evicted, never refused), so #6 at 2400 ms still starts and succeeds!
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                let plan: VirtualConnectConnection.ConnectPlan
                let frames: [(delayMs: UInt64, result: Result<WireFrame, SignalFailure>)]
                switch index {
                case 0:
                    plan = .hangUntilClosed // Evicted at 1200 ms
                    frames = []
                case 1:
                    plan = .afterDelayConnect(900, .refused) // Refused at 1300 ms
                    frames = []
                case 2:
                    plan = .afterDelayConnect(500, .refused) // Refused at 1300 ms
                    frames = []
                case 3, 4, 5:
                    plan = .immediateConnect(.refused)
                    frames = []
                default:
                    plan = .afterDelayMs(20, .success(boundary))
                    frames = [(delayMs: 20, result: .success(challenge))]
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: plan,
                    clock: clock,
                    incomingFrames: frames,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected #6 to succeed because evicted #0 was not refused")
                return
            }
            XCTAssertEqual(clock.nowMs(), 2_440)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200, 1_600, 2_000, 2_400])
            await ch.close()
        }

        // Subcase F: Short openTimeoutMs (1000 ms, 400 ms stagger) where only 2 connects fit (0, 400 ms):
        // fewer than 3 connects were started, so refusal MUST NOT be reported; waits for the 1000 ms deadline (.timeout).
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediateConnect(.refused),
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(openTimeoutMs: 1_000, connectStaggerMs: 400, maxParallelConnects: 3),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 600, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "Refusal must NOT be reported when fewer than 3 connects were started")
            await clock.run(until: 1_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .timeout)
            } else {
                XCTFail("Expected .timeout when fewer than 3 connects were started")
            }
            XCTAssertEqual(clock.nowMs(), 1_000)
            XCTAssertEqual(transport.launchTimes, [0, 400])
        }
    }

    func testVirtualTimeThreeRefusedFourthConnects() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // Case 1: Three connects (#0, #1, #2) are refused while the fourth (#3, started at 1200 ms)
        // is still open -> refusal MUST NOT be reported; #3 is waited for and connects at 1450 ms!
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                switch index {
                case 0:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayConnect(50, .refused), // Refused at 50 ms
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                case 1:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayConnect(50, .refused), // Refused at 450 ms
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                case 2:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayConnect(500, .refused), // Refused at 1300 ms (after #3 starts at 1200 ms)
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                default:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayMs(250, .success(boundary)), // #3 connects at 1450 ms
                        clock: clock,
                        incomingFrames: [(delayMs: 20, result: .success(challenge))],
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(), // 3000 ms deadline, 400 ms stagger
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            // At t = 1350 ms: #0, #1, #2 have ALL been refused (3 refusals), while #3 is still open!
            await clock.run(until: 1_350, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "Three refusals while fourth connect is still open must NOT report refusal")
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200])
            XCTAssertEqual(transport.openCount, 1, "Fourth connect #3 must remain open")

            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected fourth connect (#3) to succeed after first three were refused")
                return
            }
            XCTAssertEqual(clock.nowMs(), 1_470)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200])
            await ch.close()
            XCTAssertEqual(transport.openCount, 0)
        }

        // Case 2: Three connects (#0, #1, #2) refused while the fourth (#3) stays open past the final
        // stagger cutoff and connects right before the open deadline (1700 ms deadline, 400 ms stagger).
        do {
            let clock = VirtualSignalingClock()
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                switch index {
                case 0, 1:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .immediateConnect(.refused),
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                case 2:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayConnect(500, .refused), // Refused at 1300 ms
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                default:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayMs(450, .success(boundary)), // #3 connects at 1650 ms (before 1700 ms deadline)
                        clock: clock,
                        incomingFrames: [(delayMs: 20, result: .success(challenge))],
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
            }
            let client = SignalingClient(
                configuration: SignalingClientConfiguration(openTimeoutMs: 1_700, connectStaggerMs: 400, maxParallelConnects: 3),
                interfaceProvider: interfaces,
                connectionFactory: transport,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            // At t = 1500 ms: stagger is over (no 5th connect fits in last 400 ms), 3 refused, #3 still open.
            await clock.run(until: 1_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "Open fourth connect must be waited for until the deadline")
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200])

            await clock.run(until: 2_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected open fourth connect (#3) to succeed before deadline")
                return
            }
            XCTAssertEqual(clock.nowMs(), 1_670)
            XCTAssertEqual(transport.launchTimes, [0, 400, 800, 1_200])
            await ch.close()
            XCTAssertEqual(transport.openCount, 0)
        }
    }

    func testTransientNoRouteMissingAddressAndSocketErrorsRecoverAt1000_1900_2300ms() async {
        let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // 1. BSD transport error classification: ONLY ECONNREFUSED from connect() or SO_ERROR produces `.refused`.
        //    EHOSTUNREACH, ENETUNREACH, ENETDOWN, EADDRNOTAVAIL, ETIMEDOUT, socket() failure,
        //    configureOptions() failure, and bind(EADDRNOTAVAIL) all produce `.transient` (with `connectStarted`
        //    true ONLY when connect() actually ran).
        #if os(macOS)
        do {
            let ifaces = StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
            ])

            func makeFakeBSD(ops: BSDSocketOps) -> BSDFramedConnection {
                BSDFramedConnection(
                    outboundLocalAddress: "100.64.0.10",
                    expectedInterfaceName: "utun4",
                    expectedInterfaceIndex: 11,
                    remoteAddress: "100.64.10.1",
                    remotePort: 47611,
                    socketOps: ops
                )
            }

            func makeConnectedPipeFD() -> (Int32, Int32) {
                var fds: [Int32] = [-1, -1]
                XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
                return (fds[0], fds[1])
            }

            let directCases: [(errno: Int32, expected: SignalingConnectResult)] = [
                (ECONNREFUSED, .refused),
                (EHOSTUNREACH, .transient(connectStarted: true, failure: .unavailable)),
                (ENETUNREACH, .transient(connectStarted: true, failure: .unavailable)),
                (ENETDOWN, .transient(connectStarted: true, failure: .unavailable)),
                (EADDRNOTAVAIL, .transient(connectStarted: true, failure: .unavailable)),
                (ETIMEDOUT, .transient(connectStarted: true, failure: .timeout)),
            ]
            for (errCode, expected) in directCases {
                let (s0, s1) = makeConnectedPipeFD()
                defer { Darwin.close(s1) }
                let ops = BSDSocketOps(
                    makeSocket: { (s0, 0) },
                    configureOptions: { _ in true },
                    bindInterface: { _, _, _ in nil },
                    bindLocal: { _, _ in (0, 0) },
                    connectRemote: { _, _ in (-1, errCode) },
                    readSOError: { _ in (0, 0) },
                    verifyBoundary: { _, _, _, _, _, _ in .success(boundary) }
                )
                let res = await makeFakeBSD(ops: ops).connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
                XCTAssertEqual(res, expected, "Direct connect() errno=\(errCode) mismatch")
            }

            for (errCode, expected) in directCases {
                let (s0, s1) = makeConnectedPipeFD()
                defer { Darwin.close(s1) }
                let ops = BSDSocketOps(
                    makeSocket: { (s0, 0) },
                    configureOptions: { _ in true },
                    bindInterface: { _, _, _ in nil },
                    bindLocal: { _, _ in (0, 0) },
                    connectRemote: { _, _ in (-1, EINPROGRESS) },
                    readSOError: { _ in (0, errCode) },
                    verifyBoundary: { _, _, _, _, _, _ in .success(boundary) }
                )
                let res = await makeFakeBSD(ops: ops).connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
                XCTAssertEqual(res, expected, "SO_ERROR errno=\(errCode) mismatch")
            }

            do {
                let ops = BSDSocketOps(
                    makeSocket: { (-1, EMFILE) },
                    configureOptions: { _ in true },
                    bindInterface: { _, _, _ in nil },
                    bindLocal: { _, _ in (0, 0) },
                    connectRemote: { _, _ in (0, 0) },
                    readSOError: { _ in (0, 0) },
                    verifyBoundary: { _, _, _, _, _, _ in .success(boundary) }
                )
                let res = await makeFakeBSD(ops: ops).connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
                XCTAssertEqual(res, .transient(connectStarted: false, failure: .unavailable))
            }
            do {
                let (s0, s1) = makeConnectedPipeFD()
                defer { Darwin.close(s1) }
                let ops = BSDSocketOps(
                    makeSocket: { (s0, 0) },
                    configureOptions: { _ in false },
                    bindInterface: { _, _, _ in nil },
                    bindLocal: { _, _ in (0, 0) },
                    connectRemote: { _, _ in (0, 0) },
                    readSOError: { _ in (0, 0) },
                    verifyBoundary: { _, _, _, _, _, _ in .success(boundary) }
                )
                let res = await makeFakeBSD(ops: ops).connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
                XCTAssertEqual(res, .transient(connectStarted: false, failure: .unavailable))
            }
            do {
                let (s0, s1) = makeConnectedPipeFD()
                defer { Darwin.close(s1) }
                let ops = BSDSocketOps(
                    makeSocket: { (s0, 0) },
                    configureOptions: { _ in true },
                    bindInterface: { _, _, _ in nil },
                    bindLocal: { _, _ in (-1, EADDRNOTAVAIL) },
                    connectRemote: { _, _ in (0, 0) },
                    readSOError: { _ in (0, 0) },
                    verifyBoundary: { _, _, _, _, _, _ in .success(boundary) }
                )
                let res = await makeFakeBSD(ops: ops).connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
                XCTAssertEqual(res, .transient(connectStarted: false, failure: .unavailable))
            }
        }
        #endif

        // 2. No route (transient connect errors: EHOSTUNREACH / ENETUNREACH / ENETDOWN / EADDRNOTAVAIL / ETIMEDOUT)
        //    for the first 1.0, 1.9, and 2.3 s, then the Mac answers -> attempt succeeds on the 400 ms schedule!
        let transientRecoveryScenarios: [(recoveryMs: UInt64, expectedSuccessLaunchMs: UInt64)] = [
            (1_000, 1_200),
            (1_900, 2_000),
            (2_300, 2_400),
        ]
        for (recoveryMs, expectedLaunchMs) in transientRecoveryScenarios {
            let clock = VirtualSignalingClock()
            let interfaces = StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
            ])
            let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
                if launchMs < recoveryMs {
                    let failure: SignalFailure = (index % 2 == 0) ? .unavailable : .timeout
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .immediateConnect(.transient(connectStarted: true, failure: failure)),
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .afterDelayConnect(20, .connected(boundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 20, result: .success(challenge))],
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected openSession to succeed after no-route for \(recoveryMs) ms")
                continue
            }
            XCTAssertEqual(clock.nowMs(), expectedLaunchMs + 40)
            XCTAssertEqual(transport.launchTimes.last, expectedLaunchMs)
            await ch.close()
        }

        // 3. Missing local Tailscale address for the first 1.0, 1.9, and 2.3 s, then tunnel returns
        //    (with a newly assigned IPv4 and utun index) -> re-lookup picks up the fresh local address and succeeds!
        for (recoveryMs, expectedLaunchMs) in transientRecoveryScenarios {
            let clock = VirtualSignalingClock()
            let interfaces = StubInterfaceProvider([])
            let freshAddress = "100.64.0.77"
            let freshIndex: UInt32 = 19
            let freshBoundary = LinkBoundary(local: freshAddress, remote: "100.64.10.1", index: freshIndex)
            let seenLocals = LockedBox<[(String, UInt32)]>([])
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .afterDelayConnect(20, .connected(freshBoundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 20, result: .success(challenge))],
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let wrappedFactory = MockTransportClientFactory { local, ifName, ifIdx, remote, port in
                seenLocals.withLock { $0.append((local, ifIdx)) }
                return try transport.makeConnection(
                    localAddress: local,
                    interfaceName: ifName,
                    interfaceIndex: ifIdx,
                    remoteAddress: remote,
                    port: port
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: wrappedFactory, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            clock.schedule(at: recoveryMs) {
                interfaces.setInterfaces([
                    LocalInterfaceAddress(name: "utun9", index: freshIndex, address: freshAddress),
                ])
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected openSession to succeed after missing Tailscale address recovers at \(recoveryMs) ms")
                continue
            }
            XCTAssertEqual(ch.boundary, freshBoundary)
            XCTAssertEqual(clock.nowMs(), expectedLaunchMs + 40)
            XCTAssertEqual(seenLocals.value.count, 1)
            XCTAssertEqual(seenLocals.value.first?.0, freshAddress)
            XCTAssertEqual(seenLocals.value.first?.1, freshIndex)
            await ch.close()
        }

        // 4. Socket-creation (factory) failures and pre-connect failures do NOT count as started connects:
        //    (a) Factory failures for 1.0, 1.9, 2.3 s continue staggering and succeed when Mac answers.
        for (recoveryMs, expectedLaunchMs) in transientRecoveryScenarios {
            let clock = VirtualSignalingClock()
            let interfaces = StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
            ])
            let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
                if launchMs < recoveryMs {
                    throw SignalFailure.unavailable
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .afterDelayConnect(20, .connected(boundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 20, result: .success(challenge))],
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected openSession to succeed after factory socket failures clear at \(recoveryMs) ms")
                continue
            }
            XCTAssertEqual(clock.nowMs(), expectedLaunchMs + 40)
            await ch.close()
        }

        //    (b) Two ECONNREFUSED + one socket creation failure (connectStarted == false) -> only 2 connects
        //        really started, so MUST NOT report refusal at 800 ms; 4th slot at 1200 ms succeeds!
        do {
            let clock = VirtualSignalingClock()
            let interfaces = StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
            ])
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                switch index {
                case 0, 1:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .immediateConnect(.refused),
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                case 2:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .immediateConnect(.transient(connectStarted: false, failure: .unavailable)),
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                default:
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayConnect(20, .connected(boundary)),
                        clock: clock,
                        incomingFrames: [(delayMs: 20, result: .success(challenge))],
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 1_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            XCTAssertFalse(done.value, "2 refusals + 1 pre-connect socket failure must not report refusal")
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected slot 3 (1200 ms) to succeed")
                return
            }
            XCTAssertEqual(clock.nowMs(), 1_240)
            await ch.close()
        }

        //    (c) One socket creation failure (0 ms, connectStarted == false) + three ECONNREFUSED (400, 800, 1200 ms)
        //        -> all 3 really started connects were refused -> reports .unavailable at 1200 ms!
        do {
            let clock = VirtualSignalingClock()
            let interfaces = StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
            ])
            let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
                if index == 0 {
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .immediateConnect(.transient(connectStarted: false, failure: .unavailable)),
                        clock: clock,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .immediateConnect(.refused),
                    clock: clock,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client = SignalingClient(interfaceProvider: interfaces, connectionFactory: transport, clock: clock)
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }
            await clock.run(until: 3_000, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .unavailable)
            } else {
                XCTFail("Expected .unavailable once 3 really started connects were all refused")
            }
            XCTAssertEqual(clock.nowMs(), 1_200)
        }
    }

    func testEvictedTransportConfirmsDescriptorClosedBeforeNextConnectStarts() async {
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10"),
        ])

        // Async descriptor close takes 5 virtual ms after close() is requested (modeling DispatchSource
        // cancel latency before Darwin.close(fd) actually runs). The next connect MUST wait for the
        // evicted socket's descriptor closure confirmation BEFORE creating socket #3/#4/#5/#6 so peak
        // really-open sockets NEVER exceeds 3!
        let clock = VirtualSignalingClock()
        let transport = VirtualNetworkTransport(clock: clock) { index, _, onStart, onClose in
            VirtualConnectConnection(
                index: index,
                remoteIPv4Hint: "100.64.10.1",
                plan: .hangUntilClosed,
                clock: clock,
                asyncCloseDelayMs: 5,
                onStartEntered: onStart,
                onFirstClose: onClose
            )
        }
        let client = SignalingClient(
            configuration: SignalingClientConfiguration(), // 3000 ms deadline, 400 ms stagger, max 3
            interfaceProvider: interfaces,
            connectionFactory: transport,
            clock: clock
        )
        let done = LockedBox(false)
        let openTask = Task {
            let res = await client.openSession(
                host: "100.64.10.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock)
            )
            done.withLock { $0 = true }
            return res
        }

        await clock.run(until: 3_500, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
        if case .failure(let err) = await openTask.value {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected .timeout")
        }

        XCTAssertLessThanOrEqual(
            transport.maxConcurrentOpen,
            3,
            "At most 3 sockets may really be open at any time even when close() is asynchronous (observed max=\(transport.maxConcurrentOpen))"
        )
        XCTAssertEqual(transport.connections.count, 7)

        // Verify strict ordering: each evicted socket's descriptor close occurred BEFORE its replacement opened!
        let events = transport.events
        for (evictedIdx, replacementIdx) in [(0, 3), (1, 4), (2, 5), (3, 6)] {
            let closePos = events.firstIndex {
                if case .close(let i, _, _) = $0 { return i == evictedIdx }
                return false
            }
            let openPos = events.firstIndex {
                if case .open(let i, _, _) = $0 { return i == replacementIdx }
                return false
            }
            XCTAssertNotNil(closePos)
            XCTAssertNotNil(openPos)
            if let c = closePos, let o = openPos {
                XCTAssertLessThan(
                    c,
                    o,
                    "Evicted socket #\(evictedIdx) descriptor must be closed before socket #\(replacementIdx) starts"
                )
            }
        }

        // Subcase B: Another socket connects and wins WHILE awaiting the evicted socket's async
        // descriptor closure -> replacement socket #3 MUST NOT be created after eviction completes!
        do {
            let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
            let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))
            let clock2 = VirtualSignalingClock()
            let transport2 = VirtualNetworkTransport(clock: clock2) { index, _, onStart, onClose in
                if index == 1 {
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: "100.64.10.1",
                        plan: .afterDelayConnect(820, .connected(boundary)), // Wins at 400 + 820 = 1220 ms during #0's 50 ms close!
                        clock: clock2,
                        incomingFrames: [(delayMs: 10, result: .success(challenge))],
                        asyncCloseDelayMs: 50,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock2,
                    asyncCloseDelayMs: 50,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client2 = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport2,
                clock: clock2
            )
            let done2 = LockedBox(false)
            let task2 = Task {
                let res = await client2.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock2)
                )
                done2.withLock { $0 = true }
                return res
            }
            await clock2.run(until: 2_000, pendingCount: { transport2.pendingStarts }, stopWhen: { done2.value })
            guard case .success(let ch2) = await task2.value else {
                XCTFail("Expected #1 to win at 1220 ms during #0 eviction close")
                return
            }
            XCTAssertEqual(transport2.connections.count, 3, "Replacement #3 must NOT be created after #1 already won during eviction wait")
            XCTAssertLessThanOrEqual(transport2.maxConcurrentOpen, 3)
            await ch2.close()
        }

        // Subcase C: Remaining deadline enters the final 400 ms tail WHILE awaiting evicted socket #3's
        // slow close at t = 2400 ms (close finishes at 2650 ms -> only 350 ms left <= 400 ms tail) ->
        // socket #6 MUST NOT be created!
        do {
            let clock3 = VirtualSignalingClock()
            let transport3 = VirtualNetworkTransport(clock: clock3) { index, _, onStart, onClose in
                VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: "100.64.10.1",
                    plan: .hangUntilClosed,
                    clock: clock3,
                    asyncCloseDelayMs: (index == 3) ? 250 : 5,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
            let client3 = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: transport3,
                clock: clock3
            )
            let done3 = LockedBox(false)
            let task3 = Task {
                let res = await client3.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock3)
                )
                done3.withLock { $0 = true }
                return res
            }
            await clock3.run(until: 3_500, pendingCount: { transport3.pendingStarts }, stopWhen: { done3.value })
            if case .failure(let err) = await task3.value {
                XCTAssertEqual(err, .timeout)
            } else {
                XCTFail("Expected .timeout")
            }
            XCTAssertEqual(transport3.connections.count, 6, "Socket #6 must NOT be created when eviction wait pushes remaining time into the last 400 ms")
            XCTAssertLessThanOrEqual(transport3.maxConcurrentOpen, 3)
        }
    }

    #if os(macOS)
    private static func boundTCPClientSocketCount(localAddress: String, excludingFDs: Set<Int32> = []) -> Int {
        guard let dir = opendir("/dev/fd") else { return 0 }
        defer { closedir(dir) }
        let dirFD = dirfd(dir)
        var count = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            guard let fd = Int32(name), fd != dirFD, !excludingFDs.contains(fd) else { continue }
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else { continue }
            if let local = BSDSocketHelpers.localEndpoint(fd), local.address == localAddress {
                count += 1
            }
        }
        return count
    }

    func testRealSocketsAtMostThreeOpenAtEachStartAndScheduleDriftSmall() async throws {
        let live = try await requireLiveTailscale()
        let liveID = live.identity
        let iface = live.interface

        let stallingServer = try FullBacklogStallingTCPServer(
            localAddress: liveID.selfAddress,
            interfaceIndex: iface.index,
            port: 47_665
        )
        defer { stallingServer.stop() }

        // Warm up one short attempt so lazy runtime fds exist before measuring.
        let warmupClient = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 500,
                openTimeoutMs: 120,
                negotiationTimeoutMs: 500,
                connectStaggerMs: 25,
                maxParallelConnects: Timing.senderMaxParallelConnects
            )
        )
        _ = await warmupClient.openSession(
            host: liveID.selfAddress,
            port: stallingServer.port,
            codec: FakeClientSessionCodec()
        )
        try? await Task.sleep(for: .milliseconds(150))

        let baselineBoundSockets = Self.boundTCPClientSocketCount(localAddress: liveID.selfAddress)
        let baselineFDs = Self.openFileDescriptorCount()

        final class TimingCloseWrapper: SignalingConnection, @unchecked Sendable {
            let inner: any SignalingConnection
            let onCloseWaitUs: @Sendable (Int64) -> Void
            var connectionID: UUID { inner.connectionID }
            var remoteIPv4Hint: String? { inner.remoteIPv4Hint }
            var isClosedSnapshot: Bool { inner.isClosedSnapshot }

            init(inner: any SignalingConnection, onCloseWaitUs: @escaping @Sendable (Int64) -> Void) {
                self.inner = inner
                self.onCloseWaitUs = onCloseWaitUs
            }

            func startAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> Result<LinkBoundary, SignalFailure> {
                await inner.startAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
            }

            func connectAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> SignalingConnectResult {
                await inner.connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
            }

            func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
                await inner.readFrame(timeoutMs: timeoutMs)
            }

            func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
                await inner.writeFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs)
            }

            func enqueueWriteFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64, completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void) {
                inner.enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs, completion: completion)
            }

            func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
                await inner.startDisconnectWatch(onEvent: onEvent)
            }

            func checkLiveBeforeTicketTransfer() -> SignalFailure? {
                inner.checkLiveBeforeTicketTransfer()
            }

            func stopDisconnectWatch() {
                inner.stopDisconnectWatch()
            }

            func close() {
                inner.close()
            }

            func closeAndWaitForDescriptorClosed() async {
                let t0 = ContinuousClock.now
                await inner.closeAndWaitForDescriptorClosed()
                let elapsed = t0.duration(to: ContinuousClock.now)
                let us = elapsed.components.seconds * 1_000_000 + elapsed.components.attoseconds / 1_000_000_000_000
                onCloseWaitUs(us)
            }
        }

        let baseFactory = BSDTransportClientFactory()
        let clock = ContinuousSignalingClock()
        var overallMaxScheduleDelayMs: Int64 = 0
        let maxEvictWaitUsBox = LockedBox<Int64>(0)
        var allBoundDeltas: [[Int]] = []
        var allFDDeltas: [[Int]] = []

        for run in 0..<3 {
            let startTimes = LockedBox<[UInt64]>([])
            let boundDeltasAtStart = LockedBox<[Int]>([])
            let fdDeltasAtStart = LockedBox<[Int]>([])
            let inspectingFactory = MockTransportClientFactory { local, ifName, ifIdx, remote, port in
                let now = clock.nowMs()
                let boundNow = Self.boundTCPClientSocketCount(localAddress: local)
                let fdsNow = Self.openFileDescriptorCount()
                startTimes.withLock { $0.append(now) }
                boundDeltasAtStart.withLock { $0.append(boundNow - baselineBoundSockets) }
                fdDeltasAtStart.withLock { $0.append(fdsNow - baselineFDs) }
                let rawConn = try baseFactory.makeConnection(
                    localAddress: local,
                    interfaceName: ifName,
                    interfaceIndex: ifIdx,
                    remoteAddress: remote,
                    port: port
                )
                return TimingCloseWrapper(inner: rawConn) { us in
                    maxEvictWaitUsBox.withLock { if us > $0 { $0 = us } }
                }
            }

            let client = SignalingClient(
                configuration: SignalingClientConfiguration(
                    frameWaitTimeoutMs: Timing.frameWaitTimeoutMs,
                    openTimeoutMs: Timing.senderOpenTimeoutMs,
                    negotiationTimeoutMs: Timing.senderNegotiationTimeoutMs,
                    connectStaggerMs: Timing.senderConnectStaggerMs,
                    maxParallelConnects: Timing.senderMaxParallelConnects
                ),
                connectionFactory: inspectingFactory,
                clock: clock
            )
            let res = await client.openSession(
                host: liveID.selfAddress,
                port: stallingServer.port,
                codec: FakeClientSessionCodec(clock: clock)
            )
            if case .failure(let err) = res {
                XCTAssertEqual(err, .timeout)
            } else {
                XCTFail("Expected .timeout against full-backlog stalling server")
            }

            let times = startTimes.value
            let bDeltas = boundDeltasAtStart.value
            let fDeltas = fdDeltasAtStart.value
            allBoundDeltas.append(bDeltas)
            allFDDeltas.append(fDeltas)

            if !isSlowMachine {
                XCTAssertEqual(times.count, 7, "Run \(run): expected 7 staggered starts in 3000 ms (0..2400 ms)")
            } else {
                // Under SKYMIC_SLOW_MACHINE=1, host scheduling pauses can push later staggered starts past the 2600 ms cutoff.
                XCTAssertGreaterThanOrEqual(times.count, 3, "Run \(run): expected multiple staggered starts in 3000 ms")
            }
            for i in 0..<bDeltas.count {
                // Before connect `i` opens its own descriptor, at most 2 prior client sockets may still be open
                // so that with socket `i` open, AT MOST 3 sockets are REALLY open simultaneously!
                XCTAssertLessThanOrEqual(
                    bDeltas[i],
                    2,
                    "Run \(run) start #\(i): \(bDeltas[i]) prior client sockets still open before creating next socket (would exceed max 3! deltas=\(bDeltas))"
                )
            }

            if let t0 = times.first {
                for (i, t) in times.enumerated() {
                    let nominal = Int64(t0) + Int64(i) * Int64(Timing.senderConnectStaggerMs)
                    let delayMs = Int64(t) - nominal
                    if delayMs > overallMaxScheduleDelayMs {
                        overallMaxScheduleDelayMs = delayMs
                    }
                }
            }

            // Let final 3 sockets' cancel handlers settle between runs.
            let settleDeadline = ContinuousClock.now + .seconds(15)
            while Self.boundTCPClientSocketCount(localAddress: liveID.selfAddress) > baselineBoundSockets
                && ContinuousClock.now < settleDeadline
            {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Strict <= 100 ms schedule-drift bound locally; widened to 2_500 ms under SKYMIC_SLOW_MACHINE=1 for runner thread pauses.
        let maxAllowedScheduleDelayMs: Int64 = isSlowMachine ? 2_500 : 100
        print("[CONNECT-SCHEDULE-METRIC] runs=3 maxScheduleDelayMs=\(overallMaxScheduleDelayMs) limitMs=\(maxAllowedScheduleDelayMs) maxEvictCloseWaitUs=\(maxEvictWaitUsBox.value) boundDeltas=\(allBoundDeltas) fdDeltas=\(allFDDeltas)")
        XCTAssertLessThanOrEqual(
            overallMaxScheduleDelayMs,
            maxAllowedScheduleDelayMs,
            "Waiting for evicted descriptor close must not shift the 400 ms schedule noticeably (maxDelay=\(overallMaxScheduleDelayMs) ms)"
        )
    }

    func testRealBSDSocketImmediateRefusalIsNotHiddenBehindOpenDeadline() async throws {
        let live = try await requireLiveTailscale()
        let liveID = live.identity

        // Unbound closed port on the Mac's live Tailscale IPv4 produces immediate ECONNREFUSED.
        // report refusal once three connects (0, 400, 800 ms) were refused, well before open deadline.
        let closedPort: UInt16 = 47_659
        let clock = ContinuousSignalingClock()
        let config = isSlowMachine
            ? SignalingClientConfiguration(openTimeoutMs: 10_000, connectStaggerMs: Timing.senderConnectStaggerMs)
            : SignalingClientConfiguration()
        let client = SignalingClient(configuration: config, clock: clock)
        let start = clock.nowMs()
        let result = await client.openSession(
            host: liveID.selfAddress,
            port: closedPort,
            codec: FakeClientSessionCodec(clock: clock)
        )
        let elapsedMs = clock.nowMs() - start

        if case .failure(let err) = result {
            XCTAssertEqual(err, .unavailable)
        } else {
            XCTFail("Expected .unavailable on ECONNREFUSED to closed port \(closedPort)")
        }
        XCTAssertGreaterThanOrEqual(elapsedMs, 750, "Staggered open requires 3 staggered refusals (0, 400, 800 ms) before reporting (elapsed: \(elapsedMs) ms)")
        // Strict < 1_800 ms locally (well under 3 s deadline); widened under SKYMIC_SLOW_MACHINE=1 for slow runner thread pauses.
        let maxRefusalMs: UInt64 = isSlowMachine ? 8_000 : 1_800
        XCTAssertLessThan(elapsedMs, maxRefusalMs, "3 real ECONNREFUSED refusals must report well before open deadline (elapsed: \(elapsedMs) ms, limit: \(maxRefusalMs) ms)")
    }

    private static func openFileDescriptorCount() -> Int {
        guard let dir = opendir("/dev/fd") else {
            // Fallback: scan up to current soft limit.
            var rlim = rlimit()
            let limit = (getrlimit(RLIMIT_NOFILE, &rlim) == 0) ? Int32(min(rlim.rlim_cur, 16_384)) : 4_096
            var count = 0
            for fd in 0..<limit where fcntl(fd, F_GETFD) != -1 || errno != EBADF {
                count += 1
            }
            return count
        }
        defer { closedir(dir) }
        var count = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                count += 1
            }
        }
        // Subtract 1 for the directory descriptor held open by `opendir("/dev/fd")` itself.
        return max(0, count - 1)
    }

    func testRealSocketsDescriptorCountReturnsToStartValueAfter200OpenSteps() async throws {
        let live = try await requireLiveTailscale()
        let liveID = live.identity
        let iface = live.interface

        // 1. Real SignalingListener on Tailscale IPv4 answering Hello -> Challenge.
        let testID = live.selfAllowedIdentity
        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: StubIdentityProvider(defaultResponse: .success(testID))
        )
        let livePort: UInt16 = 47_661
        let (listenerState, _) = await listener.reconcile(token: 1, port: livePort)
        XCTAssertEqual(listenerState, .listening(address: liveID.selfAddress, index: iface.index, port: livePort))
        defer { Task { await listener.stop() } }

        // 2. Real raw BSD listening socket that accepts TCP connections, stalls Challenge (never writes),
        //    and closes each accepted fd as soon as the peer closes (EOF), so we also stress close() and timeout.
        let silentServer = try SilentAcceptingTCPServer(
            localAddress: liveID.selfAddress,
            interfaceIndex: iface.index,
            port: 47_662
        )
        defer { silentServer.stop() }

        // 3. Real raw BSD listening socket with listen(fd, 1) and a full unaccepted backlog so subsequent
        //    real BSD connect() calls stay in genuine EINPROGRESS with active DispatchSourceWrite sources,
        //    exercising real sliding-window eviction (closing oldest EINPROGRESS sockets before opening newer ones).
        let stallingServer = try FullBacklogStallingTCPServer(
            localAddress: liveID.selfAddress,
            interfaceIndex: iface.index,
            port: 47_664
        )
        defer { stallingServer.stop() }

        // 4. Closed unbound port producing real ECONNREFUSED across 3 staggered real sockets per open step.
        let closedPort: UInt16 = 47_663

        let liveClient = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 10_000,
                openTimeoutMs: 10_000,
                negotiationTimeoutMs: 10_000,
                connectStaggerMs: Timing.senderConnectStaggerMs,
                maxParallelConnects: Timing.senderMaxParallelConnects
            )
        )
        let refusalClient = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 1_000,
                openTimeoutMs: isSlowMachine ? 2_500 : 450,
                negotiationTimeoutMs: 1_000,
                connectStaggerMs: 80,
                maxParallelConnects: Timing.senderMaxParallelConnects
            )
        )
        let evictionClient = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 500,
                openTimeoutMs: 140,
                negotiationTimeoutMs: 500,
                connectStaggerMs: 25,
                maxParallelConnects: Timing.senderMaxParallelConnects
            )
        )
        let cancelStallingClient = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 10_000,
                openTimeoutMs: 10_000,
                negotiationTimeoutMs: 10_000,
                connectStaggerMs: 25,
                maxParallelConnects: Timing.senderMaxParallelConnects
            )
        )
        let shortTimeoutClient = SignalingClient(
            configuration: SignalingClientConfiguration(
                frameWaitTimeoutMs: 500,
                openTimeoutMs: 60,
                negotiationTimeoutMs: 300,
                connectStaggerMs: 25,
                maxParallelConnects: Timing.senderMaxParallelConnects
            )
        )

        func waitForServersIdle(timeoutMs: UInt64 = 10_000) async {
            let deadline = ContinuousClock.now + .milliseconds(Int64(clamping: timeoutMs))
            while ContinuousClock.now < deadline {
                if await listener.pendingConnectionCount == 0 && silentServer.openClientCount == 0 {
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Warm up 1 open step of each path so any lazy runtime/kqueue descriptors exist before taking startFDCount.
        if case .success(let ch) = await liveClient.openSession(
            host: liveID.selfAddress,
            port: livePort,
            codec: FakeClientSessionCodec()
        ) {
            await ch.close()
        } else {
            XCTFail("Warm-up openSession against live listener failed")
            await listener.stop()
            return
        }
        _ = await refusalClient.openSession(
            host: liveID.selfAddress,
            port: closedPort,
            codec: FakeClientSessionCodec()
        )
        _ = await evictionClient.openSession(
            host: liveID.selfAddress,
            port: stallingServer.port,
            codec: FakeClientSessionCodec()
        )
        _ = await shortTimeoutClient.openSession(
            host: liveID.selfAddress,
            port: silentServer.port,
            codec: FakeClientSessionCodec()
        )
        await waitForServersIdle()
        try? await Task.sleep(for: .milliseconds(150))

        let startFDCount = Self.openFileDescriptorCount()

        // Execute 200 real-socket open steps exercising every real-socket staggered TCP connect path:
        //   - 70 successful Hello/Challenge open + close cycles on real SignalingListener
        //   - 30 refused open steps against closed port (3+ real BSD sockets each)
        //   - 40 EINPROGRESS sliding-window eviction + deadline steps (5 real EINPROGRESS sockets each = ~200 sockets)
        //   - 20 handle.close() steps during real EINPROGRESS sliding-window connect
        //   - 20 handle.close() steps while awaiting Challenge
        //   - 20 open-timeout steps while awaiting Challenge
        var closedPortRefusals = 0
        for step in 0..<200 {
            switch step {
            case 0..<70:
                // Keep within the listener's 4-per-source pending quota while earlier closes drain on EOF.
                while await listener.pendingConnectionCount >= Timing.maxPendingConnectionsPerSource {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                let res = await liveClient.openSession(
                    host: liveID.selfAddress,
                    port: livePort,
                    codec: FakeClientSessionCodec()
                )
                guard case .success(let ch) = res else {
                    XCTFail("Real open step \(step) failed unexpectedly: \(res)")
                    await listener.stop()
                    return
                }
                await ch.close()

            case 70..<100:
                let res = await refusalClient.openSession(
                    host: liveID.selfAddress,
                    port: closedPort,
                    codec: FakeClientSessionCodec()
                )
                if case .failure(let err) = res {
                    // macOS kernel TCP RST rate limiting (net.inet.tcp.rst_rlc_enable=1) may occasionally
                    // drop a RST during rapid closed-port bursts, causing that step to hit .timeout instead.
                    XCTAssertTrue(
                        err == .unavailable || err == .timeout,
                        "Expected .unavailable (or kernel RST-rate-limited .timeout) at step \(step), got \(err)"
                    )
                    if err == .unavailable {
                        closedPortRefusals += 1
                    }
                } else {
                    XCTFail("Expected refusal/timeout on closed port at step \(step)")
                }

            case 100..<140:
                let res = await evictionClient.openSession(
                    host: liveID.selfAddress,
                    port: stallingServer.port,
                    codec: FakeClientSessionCodec()
                )
                if case .failure(let err) = res {
                    XCTAssertEqual(err, .timeout, "Expected .timeout on EINPROGRESS sliding-window step \(step)")
                } else {
                    XCTFail("Expected .timeout on stalling backlog server at step \(step)")
                }

            case 140..<160:
                let handle = SignalingOpenHandle()
                let task = Task {
                    await cancelStallingClient.openSession(
                        host: liveID.selfAddress,
                        port: stallingServer.port,
                        codec: FakeClientSessionCodec(),
                        handle: handle
                    )
                }
                try? await Task.sleep(for: .milliseconds(80))
                handle.close()
                if case .failure(let err) = await task.value {
                    XCTAssertEqual(err, .cancelled, "Expected .cancelled on EINPROGRESS close at step \(step)")
                } else {
                    XCTFail("Expected .cancelled at step \(step)")
                }

            case 160..<180:
                let handle = SignalingOpenHandle()
                let task = Task {
                    await liveClient.openSession(
                        host: liveID.selfAddress,
                        port: silentServer.port,
                        codec: FakeClientSessionCodec(),
                        handle: handle
                    )
                }
                try? await Task.sleep(for: .milliseconds(5))
                handle.close()
                if case .failure(let err) = await task.value {
                    XCTAssertEqual(err, .cancelled, "Expected .cancelled on Challenge close at step \(step)")
                } else {
                    XCTFail("Expected .cancelled at step \(step)")
                }

            default:
                let res = await shortTimeoutClient.openSession(
                    host: liveID.selfAddress,
                    port: silentServer.port,
                    codec: FakeClientSessionCodec()
                )
                if case .failure(let err) = res {
                    XCTAssertEqual(err, .timeout, "Expected .timeout at step \(step)")
                } else {
                    XCTFail("Expected .timeout at step \(step)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(
            closedPortRefusals,
            20,
            "Most closed-port steps must observe real ECONNREFUSED (.unavailable), got \(closedPortRefusals)/30"
        )

        await waitForServersIdle(timeoutMs: 15_000)

        // Allow asynchronous DispatchSource cancel handlers to complete Darwin.close(fd).
        let drainDeadline = ContinuousClock.now + .seconds(15)
        var endFDCount = Self.openFileDescriptorCount()
        while endFDCount > startFDCount && ContinuousClock.now < drainDeadline {
            try? await Task.sleep(for: .milliseconds(25))
            endFDCount = Self.openFileDescriptorCount()
        }

        XCTAssertEqual(
            endFDCount,
            startFDCount,
            "Open file descriptor count must return to start value after 200 real-socket open steps (start=\(startFDCount), end=\(endFDCount))"
        )

        await listener.stop()
    }

    func testVanishedInterfaceReturnsENXIOAndContinuesScheduleWhileVerifiedMismatchIsTerminal() async throws {
        // 1. Direct BSDSocketHelpers.bindSocketToInterface checks on a real TCP socket:
        //    - Vanished/non-existent interface index -> ENXIO (classified transient).
        //    - Verified mismatch (existing kernel interface index with different name) -> EINVAL (terminal).
        //    - Zero index or non-utun name -> EINVAL (terminal).
        do {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            XCTAssertGreaterThanOrEqual(sock, 0)
            defer { Darwin.close(sock) }

            let vanishedErr = BSDSocketHelpers.bindSocketToInterface(
                sock,
                interfaceIndex: 999_999,
                expectedInterfaceName: "utun4"
            )
            XCTAssertEqual(vanishedErr, ENXIO, "Gone interface index must return ENXIO, got \(String(describing: vanishedErr))")
            XCTAssertTrue(BSDSocketHelpers.isTransientInterfaceBindError(ENXIO))
            XCTAssertTrue(BSDSocketHelpers.isTransientBindError(ENXIO))

            let loIndex = if_nametoindex("lo0")
            XCTAssertGreaterThan(loIndex, 0, "Expected lo0 to exist on macOS")
            let mismatchErr = BSDSocketHelpers.bindSocketToInterface(
                sock,
                interfaceIndex: loIndex,
                expectedInterfaceName: "utun4"
            )
            XCTAssertEqual(mismatchErr, EINVAL, "Verified interface name mismatch must return EINVAL")
            XCTAssertFalse(BSDSocketHelpers.isTransientInterfaceBindError(EINVAL))

            XCTAssertEqual(
                BSDSocketHelpers.bindSocketToInterface(sock, interfaceIndex: 0, expectedInterfaceName: "utun4"),
                EINVAL
            )
            XCTAssertEqual(
                BSDSocketHelpers.bindSocketToInterface(sock, interfaceIndex: loIndex, expectedInterfaceName: "lo0"),
                EINVAL
            )
        }

        // 2. Direct BSDFramedConnection.connectAndResolveBoundary classification:
        //    - Vanished interface -> .transient(connectStarted: false, failure: .unavailable).
        //    - Verified mismatch -> .boundaryViolation.
        //    - bindLocal ENXIO -> .transient(connectStarted: false, failure: .unavailable).
        //    - bindLocal EACCES -> .boundaryViolation.
        do {
            let ifaces = StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 999_999, address: "100.64.0.10"),
            ])
            let vanishedConn = BSDFramedConnection(
                outboundLocalAddress: "100.64.0.10",
                expectedInterfaceName: "utun4",
                expectedInterfaceIndex: 999_999,
                remoteAddress: "100.64.10.1",
                remotePort: 47611
            )
            let vanishedRes = await vanishedConn.connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
            XCTAssertEqual(
                vanishedRes,
                .transient(connectStarted: false, failure: .unavailable),
                "Selected interface gone before binding must classify as transient without counting as started"
            )

            let loIndex = if_nametoindex("lo0")
            let mismatchConn = BSDFramedConnection(
                outboundLocalAddress: "100.64.0.10",
                expectedInterfaceName: "utun4",
                expectedInterfaceIndex: loIndex,
                remoteAddress: "100.64.10.1",
                remotePort: 47611
            )
            let mismatchRes = await mismatchConn.connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
            XCTAssertEqual(
                mismatchRes,
                .boundaryViolation,
                "Verified mismatch between kernel interface name and expected utun name must stay terminal .boundaryViolation"
            )

            func makePipeFD() -> (Int32, Int32) {
                var fds: [Int32] = [-1, -1]
                XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
                return (fds[0], fds[1])
            }
            let boundary = LinkBoundary(local: "100.64.0.10", remote: "100.64.10.1", index: 11)
            do {
                let (s0, s1) = makePipeFD()
                defer { Darwin.close(s1) }
                let ops = BSDSocketOps(
                    makeSocket: { (s0, 0) },
                    configureOptions: { _ in true },
                    bindInterface: { _, _, _ in nil },
                    bindLocal: { _, _ in (-1, ENXIO) },
                    connectRemote: { _, _ in (0, 0) },
                    readSOError: { _ in (0, 0) },
                    verifyBoundary: { _, _, _, _, _, _ in .success(boundary) }
                )
                let conn = BSDFramedConnection(
                    outboundLocalAddress: "100.64.0.10",
                    expectedInterfaceName: "utun4",
                    expectedInterfaceIndex: 11,
                    remoteAddress: "100.64.10.1",
                    remotePort: 47611,
                    socketOps: ops
                )
                let res = await conn.connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
                XCTAssertEqual(res, .transient(connectStarted: false, failure: .unavailable))
            }
            do {
                let (s0, s1) = makePipeFD()
                defer { Darwin.close(s1) }
                let ops = BSDSocketOps(
                    makeSocket: { (s0, 0) },
                    configureOptions: { _ in true },
                    bindInterface: { _, _, _ in nil },
                    bindLocal: { _, _ in (-1, EACCES) },
                    connectRemote: { _, _ in (0, 0) },
                    readSOError: { _ in (0, 0) },
                    verifyBoundary: { _, _, _, _, _, _ in .success(boundary) }
                )
                let conn = BSDFramedConnection(
                    outboundLocalAddress: "100.64.0.10",
                    expectedInterfaceName: "utun4",
                    expectedInterfaceIndex: 11,
                    remoteAddress: "100.64.10.1",
                    remotePort: 47611,
                    socketOps: ops
                )
                let res = await conn.connectAndResolveBoundary(timeoutMs: 10_000, interfaceProvider: ifaces)
                XCTAssertEqual(res, .boundaryViolation)
            }
        }

        // Helper wrapping a real BSDFramedConnection so VirtualSignalingClock.run waits until
        // BSDFramedConnection's DispatchQueue finishes connectAndResolveBoundary before advancing time.
        final class PendingTrackedConnection: SignalingConnection, @unchecked Sendable {
            let inner: any SignalingConnection
            let onDone: @Sendable () -> Void
            var connectionID: UUID { inner.connectionID }
            var remoteIPv4Hint: String? { inner.remoteIPv4Hint }
            var isClosedSnapshot: Bool { inner.isClosedSnapshot }

            init(inner: any SignalingConnection, onDone: @escaping @Sendable () -> Void) {
                self.inner = inner
                self.onDone = onDone
            }

            func startAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> Result<LinkBoundary, SignalFailure> {
                let res = await inner.startAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
                onDone()
                return res
            }

            func connectAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> SignalingConnectResult {
                let res = await inner.connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
                onDone()
                return res
            }

            func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> { await inner.readFrame(timeoutMs: timeoutMs) }
            func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> { await inner.writeFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) }
            func enqueueWriteFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64, completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void) { inner.enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs, completion: completion) }
            func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? { await inner.startDisconnectWatch(onEvent: onEvent) }
            func checkLiveBeforeTicketTransfer() -> SignalFailure? { inner.checkLiveBeforeTicketTransfer() }
            func stopDisconnectWatch() { inner.stopDisconnectWatch() }
            func close() { inner.close() }
            func closeAndWaitForDescriptorClosed() async { await inner.closeAndWaitForDescriptorClosed() }
        }

        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))

        // 3. Full SignalingClient 400 ms schedule on VirtualSignalingClock:
        //    Selected utun vanishes between enumeration and binding (real BSDFramedConnection -> ENXIO)
        //    at 0, 400, 800 ms, then tunnel recovers at 1000 ms on a fresh utun -> 1200 ms slot succeeds!
        do {
            let clock = VirtualSignalingClock()
            let vanishedIface = LocalInterfaceAddress(name: "utun4", index: 999_999, address: "100.64.0.10")
            let recoveredIface = LocalInterfaceAddress(name: "utun9", index: 19, address: "100.64.0.77")
            let recoveredBoundary = LinkBoundary(local: recoveredIface.address, remote: "100.64.10.1", index: recoveredIface.index)
            let interfaces = StubInterfaceProvider([vanishedIface])
            let launchTimes = LockedBox<[UInt64]>([])
            let pendingCount = LockedBox<Int>(0)

            let factory = MockTransportClientFactory { local, ifName, ifIdx, remote, port in
                launchTimes.withLock { $0.append(clock.nowMs()) }
                pendingCount.withLock { $0 += 1 }
                if ifIdx == vanishedIface.index {
                    let realConn = BSDFramedConnection(
                        outboundLocalAddress: local,
                        expectedInterfaceName: ifName,
                        expectedInterfaceIndex: ifIdx,
                        remoteAddress: remote,
                        remotePort: port
                    )
                    return PendingTrackedConnection(inner: realConn) {
                        pendingCount.withLock { $0 -= 1 }
                    }
                }
                return VirtualConnectConnection(
                    index: launchTimes.value.count - 1,
                    remoteIPv4Hint: remote,
                    plan: .afterDelayConnect(20, .connected(recoveredBoundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 20, result: .success(challenge))],
                    onStartEntered: { pendingCount.withLock { $0 -= 1 } }
                )
            }

            clock.schedule(at: 1_000) {
                interfaces.setInterfaces([recoveredIface])
            }

            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: factory,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            await clock.run(until: 3_000, pendingCount: { pendingCount.value }, stopWhen: { done.value })
            let res = await openTask.value
            guard case .success(let ch) = res else {
                XCTFail("Expected openSession to keep 400 ms schedule on ENXIO and recover at 1200 ms, got \(res)")
                return
            }
            XCTAssertEqual(ch.boundary, recoveredBoundary)
            XCTAssertEqual(launchTimes.value, [0, 400, 800, 1_200])
            XCTAssertEqual(clock.nowMs(), 1_240)
            await ch.close()
        }

        // 4. Verified mismatch (kernel index resolves to lo0, expected utun4) MUST stay terminal
        //    .boundaryViolation at t = 0 without retrying.
        do {
            let clock = VirtualSignalingClock()
            let loIndex = if_nametoindex("lo0")
            let mismatchedIface = LocalInterfaceAddress(name: "utun4", index: loIndex, address: "100.64.0.10")
            let interfaces = StubInterfaceProvider([mismatchedIface])
            let launchTimes = LockedBox<[UInt64]>([])
            let pendingCount = LockedBox<Int>(0)

            let factory = MockTransportClientFactory { local, ifName, ifIdx, remote, port in
                launchTimes.withLock { $0.append(clock.nowMs()) }
                pendingCount.withLock { $0 += 1 }
                let realConn = BSDFramedConnection(
                    outboundLocalAddress: local,
                    expectedInterfaceName: ifName,
                    expectedInterfaceIndex: ifIdx,
                    remoteAddress: remote,
                    remotePort: port
                )
                return PendingTrackedConnection(inner: realConn) {
                    pendingCount.withLock { $0 -= 1 }
                }
            }

            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: factory,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            await clock.run(until: 3_000, pendingCount: { pendingCount.value }, stopWhen: { done.value })
            if case .failure(let err) = await openTask.value {
                XCTAssertEqual(err, .boundaryViolation)
            } else {
                XCTFail("Expected terminal .boundaryViolation on verified interface mismatch")
            }
            XCTAssertEqual(launchTimes.value, [0], "Verified mismatch must terminate immediately without retrying")
            XCTAssertEqual(clock.nowMs(), 0)
        }

        // 5. Two explicit ECONNREFUSED + one vanished-interface ENXIO must NOT report refused
        //    (only 2 connects actually started); 4th slot at 1200 ms succeeds!
        do {
            let clock = VirtualSignalingClock()
            let goodIface = LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.10")
            let boundary = LinkBoundary(local: goodIface.address, remote: "100.64.10.1", index: goodIface.index)
            let interfaces = StubInterfaceProvider([goodIface])
            let launchTimes = LockedBox<[UInt64]>([])
            let pendingCount = LockedBox<Int>(0)

            let factory = MockTransportClientFactory { local, ifName, _, remote, port in
                let idx = launchTimes.withLock { list -> Int in
                    let i = list.count
                    list.append(clock.nowMs())
                    return i
                }
                pendingCount.withLock { $0 += 1 }
                switch idx {
                case 0, 1:
                    return VirtualConnectConnection(
                        index: idx,
                        remoteIPv4Hint: remote,
                        plan: .immediateConnect(.refused),
                        clock: clock,
                        onStartEntered: { pendingCount.withLock { $0 -= 1 } }
                    )
                case 2:
                    let vanishedConn = BSDFramedConnection(
                        outboundLocalAddress: local,
                        expectedInterfaceName: ifName,
                        expectedInterfaceIndex: 999_999,
                        remoteAddress: remote,
                        remotePort: port
                    )
                    return PendingTrackedConnection(inner: vanishedConn) {
                        pendingCount.withLock { $0 -= 1 }
                    }
                default:
                    return VirtualConnectConnection(
                        index: idx,
                        remoteIPv4Hint: remote,
                        plan: .afterDelayConnect(20, .connected(boundary)),
                        clock: clock,
                        incomingFrames: [(delayMs: 20, result: .success(challenge))],
                        onStartEntered: { pendingCount.withLock { $0 -= 1 } }
                    )
                }
            }

            let client = SignalingClient(
                configuration: SignalingClientConfiguration(),
                interfaceProvider: interfaces,
                connectionFactory: factory,
                clock: clock
            )
            let done = LockedBox(false)
            let openTask = Task {
                let res = await client.openSession(
                    host: "100.64.10.1",
                    port: 47611,
                    codec: FakeClientSessionCodec(clock: clock)
                )
                done.withLock { $0 = true }
                return res
            }

            await clock.run(until: 3_000, pendingCount: { pendingCount.value }, stopWhen: { done.value })
            guard case .success(let ch) = await openTask.value else {
                XCTFail("Expected 4th slot to succeed after 2 refusals + 1 vanished-interface ENXIO")
                return
            }
            XCTAssertEqual(launchTimes.value, [0, 400, 800, 1_200])
            XCTAssertEqual(clock.nowMs(), 1_240)
            await ch.close()
        }
    }

    func testClientFailsClosedWhenConfiguredInterfaceIndexMismatchesKernel() async throws {
        let live = try await requireLiveTailscale()
        let liveID = live.identity
        let iface = live.interface

        // Start a real listener so any accidental unbound connect would actually succeed.
        let testID = live.selfAllowedIdentity
        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: StubIdentityProvider(defaultResponse: .success(testID))
        )
        let port: UInt16 = 47_654
        let (state, _) = await listener.reconcile(token: 1, port: port)
        XCTAssertEqual(state, .listening(address: liveID.selfAddress, index: iface.index, port: port))
        defer { Task { await listener.stop() } }

        // 1. Non-existent (gone) interface index -> returns ENXIO (transient), retries on schedule
        //    without ever connecting to the live listener, and fails closed with .timeout at deadline.
        let bogusClient = SignalingClient(
            configuration: SignalingClientConfiguration(openTimeoutMs: 600, connectStaggerMs: 200),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: iface.name, index: 999_999, address: liveID.selfAddress),
            ])
        )
        let bogusRes = await bogusClient.openSession(host: liveID.selfAddress, port: port, codec: FakeClientSessionCodec())
        if case .failure(let err) = bogusRes {
            XCTAssertEqual(err, .timeout)
        } else {
            XCTFail("Expected fail-closed .timeout for permanently gone client interface index")
        }

        // 2. Verified mismatch: wrong interface index (en0) paired with utun name -> must fail closed immediately with .boundaryViolation.
        if let lan = SystemLocalInterfaceProvider().ipv4Interfaces().first(where: { $0.name.hasPrefix("en") && $0.index != 0 }) {
            let wrongClient = SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: iface.name, index: lan.index, address: liveID.selfAddress),
                ])
            )
            let wrongRes = await wrongClient.openSession(host: liveID.selfAddress, port: port, codec: FakeClientSessionCodec())
            if case .failure(let err) = wrongRes {
                XCTAssertEqual(err, .boundaryViolation)
            } else {
                XCTFail("Expected .boundaryViolation for mismatched client interface index \(lan.index)")
            }
        }

        await listener.stop()
    }

    func testDroppingRealBSDSessionChannelAndSuspendedBSDFramedConnectionDoesNotCrashAndClosesSocket() async throws {
        let live = try await requireLiveTailscale()
        let liveID = live.identity
        let iface = live.interface

        let testID = live.selfAllowedIdentity
        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: StubIdentityProvider(defaultResponse: .success(testID))
        )
        let livePort: UInt16 = 47_657
        let (state, _) = await listener.reconcile(token: 1, port: livePort)
        XCTAssertEqual(state, .listening(address: liveID.selfAddress, index: iface.index, port: livePort))
        defer { Task { await listener.stop() } }

        func waitForListenerIdle(timeoutMs: UInt64 = 15_000) async -> Bool {
            let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutMs))
            while ContinuousClock.now < deadline {
                if await listener.pendingConnectionCount == 0 {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return await listener.pendingConnectionCount == 0
        }

        // Subcase A: Drop an opened real BSD SignalingSessionChannel without calling close() or negotiate().
        let client = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 15_000, openTimeoutMs: 15_000, negotiationTimeoutMs: 15_000)
        )
        do {
            let opened = await client.openSession(
                host: liveID.selfAddress,
                port: livePort,
                codec: FakeClientSessionCodec()
            )
            guard case .success(let channel) = opened else {
                XCTFail("Expected live openSession to succeed")
                await listener.stop()
                return
            }
            _ = channel.boundary
            // Channel leaves scope here with suspended read/write DispatchSources on BSDFramedConnection!
        }
        let idleAfterDrop = await waitForListenerIdle()
        XCTAssertTrue(idleAfterDrop, "Server must observe EOF after opened SignalingSessionChannel is dropped without close()")

        // Subcase B: Drop a real BSD SignalingSessionChannel after a cancelled negotiate() without close().
        do {
            let opened = await client.openSession(
                host: liveID.selfAddress,
                port: livePort,
                codec: FakeClientSessionCodec()
            )
            guard case .success(let channel) = opened else {
                XCTFail("Expected live openSession B to succeed")
                await listener.stop()
                return
            }
            let cancelledNeg = Task {
                await Task.yield()
                return await channel.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8))
            }
            cancelledNeg.cancel()
            let outcome = await cancelledNeg.value
            XCTAssertEqual(outcome, .failure(.cancelled))
            // Channel leaves scope here without explicit close().
        }
        let idleAfterCancelledNeg = await waitForListenerIdle()
        XCTAssertTrue(idleAfterCancelledNeg, "Server must observe EOF after cancelled negotiate() + channel drop")

        // Subcase C: Drop a real BSDFramedConnection directly after connect + write + read (with suspended DispatchSources)
        // without ever calling close().
        do {
            let rawConn = BSDFramedConnection(
                outboundLocalAddress: liveID.selfAddress,
                expectedInterfaceName: iface.name,
                expectedInterfaceIndex: iface.index,
                remoteAddress: liveID.selfAddress,
                remotePort: livePort
            )
            let startRes = await rawConn.startAndResolveBoundary(
                timeoutMs: 10_000,
                interfaceProvider: SystemLocalInterfaceProvider()
            )
            guard case .success = startRes else {
                XCTFail("Expected raw BSDFramedConnection connect to succeed")
                await listener.stop()
                return
            }
            let hello = makeFakeHelloFrame()
            let writeRes = await rawConn.writeFrame(hello, isFinal: false, timeoutMs: 10_000)
            guard case .success = writeRes else {
                XCTFail("Expected raw Hello write to succeed")
                await listener.stop()
                return
            }
            let readRes = await rawConn.readFrame(timeoutMs: 10_000)
            guard case .success(let challenge) = readRes else {
                XCTFail("Expected raw Challenge read to succeed")
                await listener.stop()
                return
            }
            XCTAssertEqual(challenge.rawType, FrameType.challenge.rawValue)
            // rawConn leaves scope here without close() while its readSource/writeSource are suspended!
        }
        let idleAfterRawDrop = await waitForListenerIdle()
        XCTAssertTrue(idleAfterRawDrop, "Server must observe EOF after raw BSDFramedConnection is dropped without close()")

        await listener.stop()
    }
    #endif

    /// Regression for `SignalingClient.connectVerified` `deadlineTask` silently dropping a
    /// non-`CancellationError` throw from `clock.sleep(untilMs:)`, leaving `connectContinuation`
    /// with no owner to ever resume it.
    func testConnectVerifiedResolvesWhenClockSleepThrowsUnexpectedError() async {
        struct UnexpectedClockError: Error {}
        final class ThrowingSleepClock: SignalingClock, Sendable {
            func nowMs() -> UInt64 { 1_000 }
            func sleep(untilMs deadlineMs: UInt64) async throws {
                throw UnexpectedClockError()
            }
        }

        let clock = ThrowingSleepClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 12, address: "100.64.0.20"),
        ])
        let manualConn = ControllableConnectConnection(
            remoteIPv4Hint: "100.64.0.1",
            behavior: .manual(ignoreCloseBeforeResume: false),
            clock: clock
        )
        defer { manualConn.close() }

        let factory = MockTransportClientFactory { _, _, _ in manualConn }
        let client = SignalingClient(
            configuration: SignalingClientConfiguration(openTimeoutMs: 3_000),
            interfaceProvider: interfaces,
            connectionFactory: factory,
            clock: clock
        )

        let finished = expectation(description: "openSession resolved despite unexpected clock.sleep error")
        let resultBox = LockedBox<Result<SignalingSessionChannel, SignalFailure>?>(nil)
        let task = Task {
            let res = await client.openSession(
                host: "100.64.0.1",
                port: 47611,
                codec: FakeClientSessionCodec(clock: clock)
            )
            resultBox.withLock { $0 = res }
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 10.0)
        task.cancel()
        if case .failure(.timeout) = resultBox.value {
            // expected
        } else {
            XCTFail("Expected .failure(.timeout) when deadline clock sleep fails unexpectedly, got \(String(describing: resultBox.value))")
        }
    }

    /// Regression for `SignalingSessionChannel.negotiate` lacking task cancellation handling
    /// when backed by a `SignalingConnection` whose `readFrame` does not register its own
    /// cancellation handler.
    func testNegotiateCancellationClosesConnectionAndEndsWaitImmediately() async {
        let clock = ContinuousSignalingClock()
        let interfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 12, address: "100.64.0.20"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))
        let offerWritten = expectation(description: "Offer written on connection")
        let conn = ControllableConnectConnection(
            remoteIPv4Hint: "100.64.0.1",
            behavior: .immediate(.success(boundary)),
            clock: clock,
            incomingFrames: [.success(challenge)],
            onWrite: { frame in
                if frame.rawType == FrameType.offer.rawValue {
                    offerWritten.fulfill()
                }
            }
        )
        defer { conn.close() }

        let factory = MockTransportClientFactory { _, _, _ in conn }
        let client = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 30_000, negotiationTimeoutMs: 30_000),
            interfaceProvider: interfaces,
            connectionFactory: factory,
            clock: clock
        )

        let openRes = await client.openSession(
            host: "100.64.0.1",
            port: 47611,
            codec: FakeClientSessionCodec(clock: clock, waitTimeoutOverrideMs: 30_000)
        )
        guard case .success(let channel) = openRes else {
            XCTFail("Expected openSession success, got \(openRes)")
            return
        }

        let negotiateDone = expectation(description: "negotiate returned promptly on task cancellation")
        let negotiateOutcome = LockedBox<Result<Data, SignalFailure>?>(nil)
        let negotiateTask = Task {
            let res = await channel.negotiate(
                session: UUID(),
                offerSDP: Data("v=0\r\ns=cancel-neg\r\n".utf8),
                timeoutMs: 30_000
            )
            negotiateOutcome.withLock { $0 = res }
            negotiateDone.fulfill()
        }

        await fulfillment(of: [offerWritten], timeout: 10.0)
        negotiateTask.cancel()

        // Must exit immediately upon cancellation, not wait 30 s.
        await fulfillment(of: [negotiateDone], timeout: 10.0)
        if case .failure(.cancelled) = negotiateOutcome.value {
            // expected
        } else {
            XCTFail("Expected .failure(.cancelled), got \(String(describing: negotiateOutcome.value))")
        }
        XCTAssertTrue(conn.isClosedSnapshot)
    }
}

private final class HookedHelloClientSessionCodec: SignalingClientSessionCodec, @unchecked Sendable {
    private let base: FakeClientSessionCodec
    private let encodeHelloHook: @Sendable () async -> Void

    init(clock: any SignalingClock, encodeHelloHook: @escaping @Sendable () async -> Void) {
        self.base = FakeClientSessionCodec(clock: clock)
        self.encodeHelloHook = encodeHelloHook
    }

    func encodeHello() async -> Result<ClientOutboundFrame, SignalFailure> {
        await encodeHelloHook()
        return await base.encodeHello()
    }

    func verifyChallenge(_ frame: WireFrame, waitToken: UInt64) async -> Result<Void, SignalFailure> {
        await base.verifyChallenge(frame, waitToken: waitToken)
    }

    func encodeOffer(session: UUID, sdp: Data) async -> Result<ClientOutboundFrame, SignalFailure> {
        await base.encodeOffer(session: session, sdp: sdp)
    }

    func verifyOfferReply(_ frame: WireFrame, waitToken: UInt64) async -> Result<Data, SignalFailure> {
        await base.verifyOfferReply(frame, waitToken: waitToken)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        await base.handleWaitTimeout(waitToken: waitToken, deadlineMs: deadlineMs)
    }
}

#if os(macOS)
/// Minimal raw BSD TCP listener bound to Tailscale IPv4 + `IP_BOUND_IF` that accepts connections,
/// reads and discards incoming bytes without replying, and closes each accepted fd on peer EOF.
private final class SilentAcceptingTCPServer: @unchecked Sendable {
    let port: UInt16
    private let queue = DispatchQueue(label: "MicLinkSignalingTests.SilentAcceptingTCPServer")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clientSources: [Int32: DispatchSourceRead] = [:]
    private let openClientsBox = LockedBox<Int>(0)
    private var stopped = false

    var openClientCount: Int { openClientsBox.value }

    init(localAddress: String, interfaceIndex: UInt32, port: UInt16) throws {
        self.port = port

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        guard TailscaleAddress.isTailscaleIPv4(localAddress),
              inet_pton(AF_INET, localAddress, &sin.sin_addr) == 1
        else {
            throw SignalFailure.boundaryViolation
        }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw SignalFailure.unavailable
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var idx = interfaceIndex
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            Darwin.close(fd)
            throw SignalFailure.boundaryViolation
        }

        let bindRC = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw SignalFailure.unavailable
        }

        self.listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainAcceptOnQueue()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.acceptSource = source
        source.resume()
    }

    private func drainAcceptOnQueue() {
        guard !stopped, listenFD >= 0 else { return }
        while !stopped {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                return
            }
            var one: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            let flags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

            let openBox = self.openClientsBox
            openBox.withLock { $0 += 1 }
            let src = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            src.setEventHandler { [weak self] in
                guard let self else { return }
                var buf = [UInt8](repeating: 0, count: 1024)
                while true {
                    let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                    if n > 0 { continue }
                    if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
                    if n < 0 && errno == EINTR { continue }
                    if let removed = self.clientSources.removeValue(forKey: clientFD) {
                        removed.cancel()
                    }
                    return
                }
            }
            src.setCancelHandler {
                Darwin.close(clientFD)
                openBox.withLock { $0 -= 1 }
            }
            clientSources[clientFD] = src
            src.resume()
        }
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            let sources = Array(clientSources.values)
            clientSources.removeAll()
            for src in sources {
                src.cancel()
            }
            if let acceptSource {
                self.acceptSource = nil
                self.listenFD = -1
                acceptSource.cancel()
            }
        }
    }
}

/// Raw BSD TCP listener bound to Tailscale IPv4 + `IP_BOUND_IF` with `listen(fd, 1)` and
/// pre-filled unaccepted connections so subsequent outbound `connect()` calls remain in
/// genuine `EINPROGRESS` (exercising real-socket sliding-window eviction and cancellation).
private final class FullBacklogStallingTCPServer: @unchecked Sendable {
    let port: UInt16
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var fillerFDs: [Int32] = []

    init(localAddress: String, interfaceIndex: UInt32, port: UInt16) throws {
        self.port = port

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        guard TailscaleAddress.isTailscaleIPv4(localAddress),
              inet_pton(AF_INET, localAddress, &sin.sin_addr) == 1
        else {
            throw SignalFailure.boundaryViolation
        }

        let srv = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard srv >= 0 else {
            throw SignalFailure.unavailable
        }
        var one: Int32 = 1
        _ = setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(srv, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(srv, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(srv, F_GETFL, 0)
        _ = fcntl(srv, F_SETFL, flags | O_NONBLOCK)

        var idx = interfaceIndex
        guard setsockopt(srv, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            Darwin.close(srv)
            throw SignalFailure.boundaryViolation
        }

        let bindRC = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(srv, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, Darwin.listen(srv, 1) == 0 else {
            Darwin.close(srv)
            throw SignalFailure.unavailable
        }

        self.listenFD = srv

        // Fill the 1-slot listen backlog with 2 non-blocking local connects (never accepted).
        for _ in 0..<2 {
            let cfd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard cfd >= 0 else { continue }
            _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(cfd, F_SETFD, FD_CLOEXEC)
            let cflags = fcntl(cfd, F_GETFL, 0)
            _ = fcntl(cfd, F_SETFL, cflags | O_NONBLOCK)
            var cidx = interfaceIndex
            _ = setsockopt(cfd, IPPROTO_IP, IP_BOUND_IF, &cidx, socklen_t(MemoryLayout<UInt32>.size))
            _ = withUnsafePointer(to: &sin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(cfd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            fillerFDs.append(cfd)
        }
    }

    func stop() {
        lock.lock()
        let fds = fillerFDs
        fillerFDs.removeAll()
        let srv = listenFD
        listenFD = -1
        lock.unlock()

        for fd in fds where fd >= 0 {
            Darwin.close(fd)
        }
        if srv >= 0 {
            Darwin.close(srv)
        }
    }

    deinit {
        stop()
    }
}
#endif
