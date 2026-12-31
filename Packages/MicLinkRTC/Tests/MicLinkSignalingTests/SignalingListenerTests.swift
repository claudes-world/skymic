// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
@testable import MicLinkSignaling
import XCTest

final class SignalingListenerTests: XCTestCase {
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

    // MARK: - Deterministic unit tests (mock transport)

    func testRebindOnTailscaleAddressChangeCancelsTicketsAndReportsInvalidLinks() async {
        let id1 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let id2 = TailscaleIdentity(selfAddress: "100.64.0.2", peerAddresses: ["100.64.0.20"])!

        let identityProvider = StubIdentityProvider(defaultResponse: .success(id1))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            LocalInterfaceAddress(name: "utun5", index: 12, address: "100.64.0.2"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let codec = FakeServerCodec()

        let offerHeld = expectation(description: "offer held")
        let ticketCancelled = expectation(description: "ticket cancelled on rebind")
        let heldTicket = LockedBox<UUID?>(nil)
        let stateEvents = LockedBox<[(UInt64, ListenerState, Set<UUID>)]>([])

        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, invalid in
                    stateEvents.withLock { $0.append((token, state, invalid)) }
                },
                onOffer: { _, ticket, _, _, _, _, _ in
                    heldTicket.withLock { $0 = ticket }
                    offerHeld.fulfill()
                },
                onTicketCancelled: { _, ticket in
                    if ticket == heldTicket.value {
                        ticketCancelled.fulfill()
                    }
                }
            )
        )

        let (state1, inv1) = await listener.reconcile(token: 1, port: 47611)
        XCTAssertEqual(state1, .listening(address: "100.64.0.1", index: 11, port: 47611))
        XCTAssertTrue(inv1.isEmpty)
        XCTAssertEqual(listenerFactory.created.value.count, 1)

        // Admit a connection on the first listener and hold its Offer ticket.
        let sessionID = UUID()
        let oldBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let conn1 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(oldBoundary),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: sessionID, sdp: Data("v=0\r\n".utf8))),
            ]
        )
        let mockListener1 = listenerFactory.created.value[0]
        mockListener1.accept(conn1)
        await fulfillment(of: [offerHeld], timeout: 10.0)

        // Reconcile again with SAME address -> must NOT recreate listener!
        let existingLinkID = UUID()
        let (stateSame, invSame) = await listener.reconcile(
            token: 2,
            port: 47611,
            activeLinkBoundaries: [existingLinkID: oldBoundary]
        )
        XCTAssertEqual(stateSame, .listening(address: "100.64.0.1", index: 11, port: 47611))
        XCTAssertTrue(invSame.isEmpty)
        XCTAssertEqual(listenerFactory.created.value.count, 1)
        XCTAssertFalse(mockListener1.isStopped)

        // Now Tailscale address changes from 100.64.0.1 (utun4/11) to 100.64.0.2 (utun5/12)!
        await identityProvider.setDefault(.success(id2))
        let (state2, inv2) = await listener.reconcile(
            token: 3,
            port: 47611,
            activeLinkBoundaries: [existingLinkID: oldBoundary]
        )
        await fulfillment(of: [ticketCancelled], timeout: 10.0)

        XCTAssertEqual(state2, .listening(address: "100.64.0.2", index: 12, port: 47611))
        XCTAssertEqual(inv2, Set([existingLinkID]))
        XCTAssertTrue(mockListener1.isStopped)
        XCTAssertTrue(conn1.isClosedSnapshot)
        XCTAssertEqual(listenerFactory.created.value.count, 2)
        XCTAssertEqual(listenerFactory.created.value[1].localAddress, "100.64.0.2")
        XCTAssertEqual(listenerFactory.created.value[1].interfaceIndex, 12)

        // Old listener callbacks must NEVER submit offers after rebind.
        let staleConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(oldBoundary),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        mockListener1.accept(staleConn)
        let staleClosed = await Self.waitUntil(timeoutSeconds: 10.0) { staleConn.isClosedSnapshot }
        XCTAssertTrue(staleClosed)
        XCTAssertTrue(staleConn.isClosedSnapshot)

        await listener.stop()
    }

    func testGlobalAndPerSourceConnectionLimits() async {
        let peers: Set<String> = [
            "100.64.0.11", "100.64.0.12", "100.64.0.13", "100.64.0.14", "100.64.0.15",
        ]
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: peers)!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(
                maxPendingConnections: 8,
                maxPendingConnectionsPerSource: 2,
                frameWaitTimeoutMs: 5_000
            ),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        // Admit 2 connections from each of 4 peers = 8 total (at global cap).
        var admitted: [MockSignalingConnection] = []
        for peer in ["100.64.0.11", "100.64.0.12", "100.64.0.13", "100.64.0.14"] {
            for _ in 0..<2 {
                let conn = MockSignalingConnection(
                    remoteIPv4Hint: peer,
                    boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: peer, index: 11))
                )
                admitted.append(conn)
                mockListener.accept(conn)
            }
        }
        let reachedCap = await Self.waitUntil(timeoutSeconds: 10.0) {
            await listener.pendingConnectionCount == 8
        }
        XCTAssertTrue(reachedCap)

        let pendingAtCap = await listener.pendingConnectionCount
        XCTAssertEqual(pendingAtCap, 8)
        XCTAssertTrue(admitted.allSatisfy { !$0.isClosedSnapshot })

        // 3rd connection from an already-at-2 source is rejected immediately.
        let excessPerSource = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.11",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.11", index: 11))
        )
        mockListener.accept(excessPerSource)

        // 9th connection from a fresh 5th source is rejected immediately by global limit of 8.
        let excessGlobal = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.15",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.15", index: 11))
        )
        mockListener.accept(excessGlobal)
        let excessClosed = await Self.waitUntil(timeoutSeconds: 10.0) {
            excessPerSource.isClosedSnapshot && excessGlobal.isClosedSnapshot
        }
        XCTAssertTrue(excessClosed)

        XCTAssertTrue(excessPerSource.isClosedSnapshot)
        XCTAssertTrue(excessGlobal.isClosedSnapshot)
        let pendingStillCap = await listener.pendingConnectionCount
        XCTAssertEqual(pendingStillCap, 8)

        // Closing one admitted connection frees a slot for the 5th source.
        admitted[0].simulatePeerDisconnect(.cancelled)
        let slotFreed = await Self.waitUntil(timeoutSeconds: 10.0) {
            await listener.pendingConnectionCount == 7
        }
        XCTAssertTrue(slotFreed)

        let newConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.15",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.15", index: 11))
        )
        mockListener.accept(newConn)
        let replacedCap = await Self.waitUntil(timeoutSeconds: 10.0) {
            await listener.pendingConnectionCount == 8
        }
        XCTAssertTrue(replacedCap)

        XCTAssertFalse(newConn.isClosedSnapshot)
        let pendingAfterReplacement = await listener.pendingConnectionCount
        XCTAssertEqual(pendingAfterReplacement, 8)

        await listener.stop()
    }

    func testQuotaReservedSynchronouslyBeforeTaskCreationAndClosesExcessImmediately() async {
        let peers: Set<String> = [
            "100.64.0.11", "100.64.0.12", "100.64.0.13",
        ]
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: peers)!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(), // 8 total, Timing.maxPendingConnectionsPerSource (4) per source
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        // Synchronously accept 5 from peer .11 (per-source limit is 4), 4 from peer .12 (total hits 8),
        // and 3 more from peer .13 WITHOUT yielding so no spawned Task can run first!
        var peer11Conns: [MockSignalingConnection] = []
        for _ in 0..<5 {
            let conn = MockSignalingConnection(
                remoteIPv4Hint: "100.64.0.11",
                boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.11", index: 11))
            )
            peer11Conns.append(conn)
            mockListener.accept(conn)
        }
        // The 5th connection from .11 MUST already be closed synchronously on accept return!
        XCTAssertTrue(peer11Conns[4].isClosedSnapshot, "Excess per-source connection must be closed synchronously before task creation")
        XCTAssertTrue(peer11Conns.prefix(4).allSatisfy { !$0.isClosedSnapshot })

        var peer12Conns: [MockSignalingConnection] = []
        for _ in 0..<4 {
            let conn = MockSignalingConnection(
                remoteIPv4Hint: "100.64.0.12",
                boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.12", index: 11))
            )
            peer12Conns.append(conn)
            mockListener.accept(conn)
        }
        XCTAssertTrue(peer12Conns.allSatisfy { !$0.isClosedSnapshot })

        var peer13Excess: [MockSignalingConnection] = []
        for _ in 0..<3 {
            let conn = MockSignalingConnection(
                remoteIPv4Hint: "100.64.0.13",
                boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.13", index: 11))
            )
            peer13Excess.append(conn)
            mockListener.accept(conn)
        }
        // Connections 9..11 MUST already be closed synchronously before any task executes!
        XCTAssertTrue(
            peer13Excess.allSatisfy { $0.isClosedSnapshot },
            "Excess global connections (>8) must be closed synchronously before task creation"
        )
        XCTAssertEqual(
            listener.createdConnectionTaskCount,
            8,
            "At most 8 tasks may be created; excess connections must be refused before Task creation"
        )

        // Verify configuration clamps above 8 total and Timing.maxPendingConnectionsPerSource per source.
        let oversizedConfig = SignalingListenerConfiguration(
            maxPendingConnections: 64,
            maxPendingConnectionsPerSource: 32
        )
        XCTAssertEqual(oversizedConfig.maxPendingConnections, Timing.maxPendingConnections)
        XCTAssertEqual(oversizedConfig.maxPendingConnectionsPerSource, Timing.maxPendingConnectionsPerSource)

        let pendingCount = await listener.pendingConnectionCount
        XCTAssertEqual(pendingCount, 8)

        await listener.stop()
    }

    func testPeerAllowlistRefreshesOnceOnMiss() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.10"])!
        let refreshedID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.10", "100.64.0.25"])!
        let identityProvider = StubIdentityProvider(
            defaultResponse: .success(refreshedID),
            queuedResponses: [.success(initialID)]
        )
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let offerReceived = expectation(description: "newly refreshed peer admitted")

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, _, _, _, _, boundary, _ in
                    XCTAssertEqual(boundary.remoteAddress, "100.64.0.25")
                    offerReceived.fulfill()
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let callsAfterStart = await identityProvider.callCount
        XCTAssertEqual(callsAfterStart, 1)

        let mockListener = listenerFactory.created.value[0]

        // 1. Unknown peer 100.64.0.99 triggers 1 refresh, still absent -> closed.
        let unknownConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.99",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        mockListener.accept(unknownConn)
        let unknownRejected = await Self.waitUntil(timeoutSeconds: 10.0) {
            guard unknownConn.isClosedSnapshot else { return false }
            return await identityProvider.callCount == 2
        }
        XCTAssertTrue(unknownRejected)
        XCTAssertTrue(unknownConn.isClosedSnapshot)
        let callsAfterMiss = await identityProvider.callCount
        XCTAssertEqual(callsAfterMiss, 2)

        // 2. Peer 100.64.0.25 was added in that refreshed snapshot -> admitted with 0 extra refreshes!
        let newPeerConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.25",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.25", index: 11)),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )
        mockListener.accept(newPeerConn)
        await fulfillment(of: [offerReceived], timeout: 10.0)

        let callsAfterKnown = await identityProvider.callCount
        XCTAssertEqual(callsAfterKnown, 2)

        await listener.stop()
    }

    func testCancelledConnectionRejectedBeforeOfferDispatch() async {
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let codec = FakeServerCodec(offerBehavior: .admit)
        let offerAuthEntered = expectation(description: "offer auth entered")
        let offerAuthGate = TestPauseGate()
        codec.offerAuthHook.withLock {
            $0 = {
                await offerAuthGate.pause { offerAuthEntered.fulfill() }
            }
        }
        let offerDispatched = LockedBox<Bool>(false)

        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, _, _, _, _, _, _ in
                    offerDispatched.withLock { $0 = true }
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        let conn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )
        mockListener.accept(conn)

        // Half-close the client deterministically while `exchange.handleFrame(offer)` is awaiting
        // (exercising the production disconnect watch).
        await fulfillment(of: [offerAuthEntered], timeout: 10.0)
        conn.simulatePeerHalfClose(.cancelled)
        offerAuthGate.release()
        let aborted = await Self.waitUntil(timeoutSeconds: 10.0) {
            guard conn.isClosedSnapshot && codec.abortedReasons.value.last == .cancelled else { return false }
            return await listener.pendingConnectionCount == 0
        }
        XCTAssertTrue(aborted, "Cancelled connection must abort exchange and close")

        XCTAssertFalse(offerDispatched.value, "Cancelled connection must be rejected before onOffer dispatch")
        XCTAssertEqual(codec.abortedReasons.value.last, .cancelled)
        let ticketCount = await listener.pendingTicketCount
        XCTAssertEqual(ticketCount, 0)

        await listener.stop()
    }

    func testLiveListenerFailureNotifiesCallbackWithCurrentToken() async {
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let failureExp = expectation(description: "listenerFailed callback")
        let receivedToken = LockedBox<UInt64?>(nil)

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onListenerFailed: { token in
                    receivedToken.withLock { $0 = token }
                    failureExp.fulfill()
                }
            )
        )

        _ = await listener.reconcile(token: 42, port: 47611)
        listenerFactory.created.value[0].injectRuntimeFailure("ENETDOWN")
        await fulfillment(of: [failureExp], timeout: 10.0)

        XCTAssertEqual(receivedToken.value, 42)
        await listener.stop()
    }

    func testPeerRemovalOnReconcileWithUnchangedTargetEvictsConnectionsAndTickets() async {
        let id1 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20", "100.64.0.21"])!
        let id2 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.21"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(id1))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let ticket20Exp = expectation(description: "ticket for .20 held")
        let ticket21Exp = expectation(description: "ticket for .21 held")
        let cancel20Exp = expectation(description: "ticket for .20 cancelled on peer removal")
        let ticket20 = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let ticket21 = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let cancelledTickets = LockedBox<[UUID]>([])

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, boundary, _ in
                    if boundary.remoteAddress == "100.64.0.20" {
                        ticket20.withLock { $0 = (linkID, ticket, session) }
                        ticket20Exp.fulfill()
                    } else if boundary.remoteAddress == "100.64.0.21" {
                        ticket21.withLock { $0 = (linkID, ticket, session) }
                        ticket21Exp.fulfill()
                    }
                },
                onTicketCancelled: { _, ticket in
                    cancelledTickets.withLock { $0.append(ticket) }
                    if ticket == ticket20.value?.ticket {
                        cancel20Exp.fulfill()
                    }
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        let boundary20 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let boundary21 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.21", index: 11)

        // Conn A: .20 is mid-exchange (sent Hello, waiting to send Offer).
        let connMid20 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(boundary20),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        // Conn B: .20 holds an Offer ticket.
        let connTicket20 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(boundary20),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )
        // Conn C: .21 holds an Offer ticket (stays allowed).
        let connTicket21 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.21",
            boundaryResult: .success(boundary21),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )

        mockListener.accept(connMid20)
        mockListener.accept(connTicket20)
        mockListener.accept(connTicket21)
        await fulfillment(of: [ticket20Exp, ticket21Exp], timeout: 10.0)
        XCTAssertFalse(connMid20.isClosedSnapshot)

        // Remove .20 from peer list with UNCHANGED local bind target (100.64.0.1 / utun4 / 47611).
        await identityProvider.setDefault(.success(id2))
        let link20 = UUID()
        let link21 = UUID()
        let (state2, invalid2) = await listener.reconcile(
            token: 2,
            port: 47611,
            activeLinkBoundaries: [link20: boundary20, link21: boundary21]
        )
        await fulfillment(of: [cancel20Exp], timeout: 10.0)

        XCTAssertEqual(state2, .listening(address: "100.64.0.1", index: 11, port: 47611))
        XCTAssertEqual(invalid2, Set([link20]))
        XCTAssertEqual(listenerFactory.created.value.count, 1, "Unchanged bind target keeps socket alive")
        XCTAssertTrue(connMid20.isClosedSnapshot, "Mid-exchange connection for removed peer must close")
        XCTAssertTrue(connTicket20.isClosedSnapshot, "Held ticket connection for removed peer must close")
        XCTAssertFalse(connTicket21.isClosedSnapshot, "Still-allowed peer ticket must remain open")
        XCTAssertEqual(cancelledTickets.value, [ticket20.value!.ticket])

        // Replying to .21 still succeeds; replying to .20 fails with .boundaryViolation (peer evicted).
        let t20 = ticket20.value!
        let reply20 = await listener.commitAnswer(linkID: t20.linkID, ticket: t20.ticket, session: t20.session, sdp: Data("v=0\r\n".utf8)) { _ in .commit }
        if case .failure(let err) = reply20 {
            XCTAssertEqual(err, .boundaryViolation)
        } else {
            XCTFail("Expected reply for removed peer .20 to fail with .boundaryViolation")
        }
        let t21 = ticket21.value!
        let reply21 = await listener.commitAnswer(linkID: t21.linkID, ticket: t21.ticket, session: t21.session, sdp: Data("v=0\r\n".utf8)) { _ in .commit }
        if case .failure(let err) = reply21 {
            XCTFail("Expected reply for remaining peer .21 to succeed, got \(err)")
        }

        await listener.stop()
    }

    func testFailedPeerMissRefreshInvalidatesCachedIdentityAndNotifiesReceiver() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(initialID))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let offerExp = expectation(description: "initial offer held")
        let cancelExp = expectation(description: "held ticket cancelled on failed refresh")
        let failedExp = expectation(description: "listenerFailed propagated on identity loss")

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onListenerFailed: { _ in failedExp.fulfill() },
                onOffer: { _, _, _, _, _, _, _ in offerExp.fulfill() },
                onTicketCancelled: { _, _ in cancelExp.fulfill() }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]
        let boundary20 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let conn20 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(boundary20),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )
        mockListener.accept(conn20)
        await fulfillment(of: [offerExp], timeout: 10.0)

        // Tailscale identity disappears; a peer-miss refresh from .99 triggers a failed refresh.
        await identityProvider.setDefault(.failure(TailscaleIdentityError.notRunning("Stopped")))
        let missConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.99",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        mockListener.accept(missConn)

        await fulfillment(of: [cancelExp, failedExp], timeout: 10.0)
        XCTAssertTrue(missConn.isClosedSnapshot)
        XCTAssertTrue(conn20.isClosedSnapshot)
        let stillValid = await listener.isBoundaryValid(boundary20)
        XCTAssertFalse(stillValid, "Cached identity must be invalidated after a failed peer-miss refresh")

        await listener.stop()
    }

    func testStalePeerMissRefreshDoesNotOverwriteNewerReconcile() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let staleRefreshID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20", "100.64.0.99"])!
        let newerReconcileID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.21"])!

        let call2Entered = expectation(description: "peer-miss refresh entered")
        let call2Gate = TestPauseGate()

        let identityProvider = SequencedIdentityProvider { callNumber in
            switch callNumber {
            case 1:
                return initialID
            case 2:
                await call2Gate.pause { call2Entered.fulfill() }
                return staleRefreshID
            default:
                return newerReconcileID
            }
        }
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        // Start a peer-miss refresh (call 2) for .99 that suspends.
        let missConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.99",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        mockListener.accept(missConn)
        await fulfillment(of: [call2Entered], timeout: 10.0)

        // While call 2 is in flight, run a newer reconcile (call 3) that replaces peers with [.21].
        let (reconcileState, _) = await listener.reconcile(token: 2, port: 47611)
        XCTAssertEqual(reconcileState, .listening(address: "100.64.0.1", index: 11, port: 47611))

        // Release stale call 2 (which returns [.20, .99]).
        call2Gate.release()
        let missClosed = await Self.waitUntil(timeoutSeconds: 10.0) { missConn.isClosedSnapshot }
        XCTAssertTrue(missClosed, "Connection relying on stale refresh must close")

        XCTAssertTrue(missConn.isClosedSnapshot, "Connection relying on stale refresh must close")
        let valid20 = await listener.isBoundaryValid(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11))
        let valid99 = await listener.isBoundaryValid(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11))
        let valid21 = await listener.isBoundaryValid(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.21", index: 11))
        XCTAssertFalse(valid20, "Stale refresh must not reinstate removed peer .20")
        XCTAssertFalse(valid99, "Stale refresh must not admit .99")
        XCTAssertTrue(valid21, "Newer reconcile snapshot [.21] must remain active")

        await listener.stop()
    }

    func testOlderReconcileDoesNotUndoNewerPeerMissRemovalAndCoalescedCallersConsultSnapshot() async {
        // Subcase A: Periodic reconcile starts status query (call 2). A later peer-miss refresh (call 3)
        // completes FIRST and removes .20. When older call 2 returns [.20, .21], it MUST NOT reinstate .20!
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20", "100.64.0.21"])!
        let staleReconcileID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20", "100.64.0.21"])!
        let newerRefreshID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.21", "100.64.0.30"])!

        let call2Entered = expectation(description: "older reconcile status query entered")
        let call2Gate = TestPauseGate()
        let offer30Exp = expectation(description: "peer .30 admitted via newer peer-miss refresh")

        let identityProviderA = SequencedIdentityProvider { callNumber in
            switch callNumber {
            case 1:
                return initialID
            case 2:
                await call2Gate.pause { call2Entered.fulfill() }
                return staleReconcileID
            default:
                return newerRefreshID
            }
        }
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactoryA = MockTransportListenerFactory()
        let listenerA = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProviderA,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactoryA,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, _, _, _, _, boundary, _ in
                    if boundary.remoteAddress == "100.64.0.30" {
                        offer30Exp.fulfill()
                    }
                }
            )
        )

        _ = await listenerA.reconcile(token: 1, port: 47611)
        let mockListenerA = listenerFactoryA.created.value[0]

        let boundary20 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let boundary30 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.30", index: 11)
        let link20 = UUID()

        // Start slow periodic reconcile (call 2).
        let slowReconcileTask = Task {
            await listenerA.reconcile(token: 2, port: 47611, activeLinkBoundaries: [link20: boundary20])
        }
        await fulfillment(of: [call2Entered], timeout: 10.0)

        // While call 2 is in flight, peer .30 triggers peer-miss refresh (call 3) which removes .20 and adds .30!
        let conn30 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.30",
            boundaryResult: .success(boundary30),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )
        mockListenerA.accept(conn30)
        await fulfillment(of: [offer30Exp], timeout: 10.0)

        let valid20BeforeRelease = await listenerA.isBoundaryValid(boundary20)
        XCTAssertFalse(valid20BeforeRelease, "Peer .20 must be removed after newer peer-miss refresh")

        // Release older slow reconcile (call 2) returning stale [.20, .21].
        call2Gate.release()
        let (_, invalidFromSlowReconcile) = await slowReconcileTask.value

        let valid20AfterSlowReconcile = await listenerA.isBoundaryValid(boundary20)
        let valid30AfterSlowReconcile = await listenerA.isBoundaryValid(boundary30)
        XCTAssertFalse(valid20AfterSlowReconcile, "Older reconcile query MUST NOT reinstate peer .20 removed by newer peer-miss refresh")
        XCTAssertTrue(valid30AfterSlowReconcile, "Newer peer-miss snapshot containing .30 must stay installed")
        XCTAssertEqual(invalidFromSlowReconcile, Set([link20]), "Superseded reconcile must evaluate invalidLinks against current installed snapshot")

        await listenerA.stop()

        // Subcase B: Concurrent callers sharing a peer-miss refresh (call 2) superseded by a newer reconcile (call 3)
        // that includes .26 and excludes .25 -> callers consult the installed current snapshot (.26 admitted, .25 rejected).
        let baseID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.10"])!
        let staleRefreshPeers = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.10", "100.64.0.25"])!
        let reconcilePeers = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.10", "100.64.0.26"])!

        let refreshEntered = expectation(description: "shared peer-miss refresh entered")
        let refreshGate = TestPauseGate()
        let offer26Exp = expectation(description: "peer .26 admitted via installed current snapshot")
        let offer25Dispatched = LockedBox<Bool>(false)

        let identityProviderB = SequencedIdentityProvider { callNumber in
            switch callNumber {
            case 1:
                return baseID
            case 2:
                await refreshGate.pause { refreshEntered.fulfill() }
                return staleRefreshPeers
            default:
                return reconcilePeers
            }
        }
        let listenerFactoryB = MockTransportListenerFactory()
        let listenerB = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProviderB,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactoryB,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, _, _, _, _, boundary, _ in
                    if boundary.remoteAddress == "100.64.0.26" {
                        offer26Exp.fulfill()
                    } else if boundary.remoteAddress == "100.64.0.25" {
                        offer25Dispatched.withLock { $0 = true }
                    }
                }
            )
        )

        _ = await listenerB.reconcile(token: 1, port: 47611)
        let mockListenerB = listenerFactoryB.created.value[0]

        let boundary25 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.25", index: 11)
        let boundary26 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.26", index: 11)
        let conn25 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.25",
            boundaryResult: .success(boundary25),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )
        let conn26 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.26",
            boundaryResult: .success(boundary26),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )

        mockListenerB.accept(conn25)
        await fulfillment(of: [refreshEntered], timeout: 10.0)
        // Second caller joins the same in-flight peer-miss refresh.
        mockListenerB.accept(conn26)
        let joinedShared = await Self.waitUntil(timeoutSeconds: 10.0) {
            await listenerB.inFlightPeerRefreshSubscriberCount == 2
        }
        XCTAssertTrue(joinedShared, "Second caller must join the in-flight peer-miss refresh")

        // Newer reconcile (call 3) installs [.10, .26] while call 2 is still in flight.
        _ = await listenerB.reconcile(token: 2, port: 47611)

        // Release stale call 2 ([.10, .25]).
        refreshGate.release()

        await fulfillment(of: [offer26Exp], timeout: 10.0)
        let conn25Closed = await Self.waitUntil(timeoutSeconds: 10.0) { conn25.isClosedSnapshot }
        XCTAssertTrue(conn25Closed, "Peer .25 absent from installed current snapshot must be closed")
        XCTAssertTrue(conn25.isClosedSnapshot, "Peer .25 absent from installed current snapshot must be closed")
        XCTAssertFalse(offer25Dispatched.value, "Stale refresh must never admit .25")
        let valid25Final = await listenerB.isBoundaryValid(boundary25)
        let valid26Final = await listenerB.isBoundaryValid(boundary26)
        XCTAssertFalse(valid25Final)
        XCTAssertTrue(valid26Final)

        await listenerB.stop()
    }

    func testPeerRemovedDuringEncodeReplyFailsClosedWithoutSendingAnswer() async {
        let id1 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let id2 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.21"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(id1))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let codec = FakeServerCodec()

        let encodeEntered = expectation(description: "encodeReply entered")
        let encodeGate = TestPauseGate()
        codec.encodeReplyHook.withLock {
            $0 = {
                await encodeGate.pause { encodeEntered.fulfill() }
            }
        }

        let offerExp = expectation(description: "offer held")
        let repliedExp = expectation(description: "replied callback fired")
        let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let replyResultBox = LockedBox<Result<Void, SignalFailure>?>(nil)

        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    heldOffer.withLock { $0 = (linkID, ticket, session) }
                    offerExp.fulfill()
                },
                onReplied: { _, _, result in
                    replyResultBox.withLock { $0 = result }
                    repliedExp.fulfill()
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]
        let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let conn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(boundary),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )
        mockListener.accept(conn)
        await fulfillment(of: [offerExp], timeout: 10.0)

        let held = heldOffer.value!
        let replyTask = Task {
            await listener.commitAnswer(linkID: held.linkID, ticket: held.ticket, session: held.session, sdp: Data("v=0\r\n".utf8)) { _ in .commit }
        }
        await fulfillment(of: [encodeEntered], timeout: 10.0)

        // While encodeReply is suspended, remove peer .20 from the tailnet!
        await identityProvider.setDefault(.success(id2))
        _ = await listener.reconcile(token: 2, port: 47611)

        // Resume encodeReply -> must NOT send Answer!
        encodeGate.release()

        let replyOutcome = await replyTask.value
        await fulfillment(of: [repliedExp], timeout: 10.0)

        if case .failure(let err) = replyOutcome {
            XCTAssertEqual(err, .boundaryViolation)
        } else {
            XCTFail("Expected .boundaryViolation when peer removed during encodeReply")
        }
        XCTAssertFalse(
            conn.sentFrames.contains { $0.frame.rawType == FrameType.answer.rawValue },
            "Answer frame must never be transmitted to a removed peer"
        )
        XCTAssertTrue(conn.isClosedSnapshot)

        await listener.stop()
    }

    func testPeerRemovedDuringPeerMissRefreshEvictsMidPairingAndPropagatesInvalidation() async {
        let id1 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let id2 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.30"])!
        let identityProvider = StubIdentityProvider(
            defaultResponse: .success(id2),
            queuedResponses: [.success(id1)]
        )
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let codec = FakeServerCodec()
        let invalidatedExp = expectation(description: "boundary invalidation propagated")
        let removedPeersBox = LockedBox<Set<String>?>(nil)

        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onBoundaryInvalidated: { _, removed in
                    removedPeersBox.withLock { $0 = removed }
                    invalidatedExp.fulfill()
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        // .20 begins pairing (sends PairInit, receives PairResp, pauses before PairConfirmI).
        let pairInit = WireFrame(type: .pairInit, body: Data([0x01]) + Data(repeating: 0x11, count: 64))
        let conn20 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)),
            incomingFrames: [.success(pairInit)]
        )
        mockListener.accept(conn20)
        let pairRespSent = await Self.waitUntil(timeoutSeconds: 10.0) { conn20.sentFrames.count >= 1 }
        XCTAssertTrue(pairRespSent)
        XCTAssertEqual(conn20.sentFrames.count, 1)
        XCTAssertEqual(conn20.sentFrames[0].frame.rawType, FrameType.pairResp.rawValue)
        XCTAssertFalse(conn20.isClosedSnapshot)

        // New peer .30 triggers peer-miss refresh which returns [.30] (removing .20!).
        let conn30 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.30",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.30", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        mockListener.accept(conn30)
        await fulfillment(of: [invalidatedExp], timeout: 10.0)

        XCTAssertEqual(removedPeersBox.value, Set(["100.64.0.20"]))
        XCTAssertTrue(conn20.isClosedSnapshot, "Mid-pairing connection for removed peer .20 must close immediately")
        XCTAssertEqual(codec.completedPairings.value, 0)

        await listener.stop()
    }

    func testStopCancelsInFlightListenerStartup() async {
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let startEntered = expectation(description: "listener start entered")
        listenerFactory.nextSuspendStartUntilStop.withLock { $0 = true }
        listenerFactory.nextOnStartEntered.withLock {
            $0 = { startEntered.fulfill() }
        }

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory
        )

        let reconcileTask = Task {
            await listener.reconcile(token: 1, port: 47611)
        }
        await fulfillment(of: [startEntered], timeout: 10.0)

        // Calling stop() while start() is suspended MUST cancel the starting listener!
        await listener.stop(token: 2)
        let mock = listenerFactory.created.value[0]
        XCTAssertTrue(mock.isStopped, "stop() must cancel an in-flight starting listener")

        let reconcileFinished = expectation(description: "superseded reconcile unblocked")
        Task {
            _ = await reconcileTask.value
            reconcileFinished.fulfill()
        }
        await fulfillment(of: [reconcileFinished], timeout: 10.0)
        let finalState = await listener.currentState
        XCTAssertEqual(finalState, .stopped)
    }

    func testSupersededLiveFailureTeardownDoesNotOverwriteNewerReconcileState() async {
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let stopEntered = expectation(description: "old listener stop entered during runtime failure")
        let stopResumed = expectation(description: "old listener stop finished after release")
        let stopGate = TestPauseGate()
        listenerFactory.nextStopGate.withLock {
            $0 = {
                await stopGate.pause { stopEntered.fulfill() }
                stopResumed.fulfill()
            }
        }

        let failedTokens = LockedBox<[UInt64]>([])
        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onListenerFailed: { token in
                    failedTokens.withLock { $0.append(token) }
                }
            )
        )

        let (s1, _) = await listener.reconcile(token: 1, port: 47611)
        XCTAssertEqual(s1, .listening(address: "100.64.0.1", index: 11, port: 47611))

        // Trigger a runtime failure whose teardown suspends inside oldListener.stop().
        listenerFactory.created.value[0].injectRuntimeFailure("ENETDOWN")
        await fulfillment(of: [stopEntered], timeout: 15.0)

        // While the failure teardown is suspended, a newer reconcile binds port 47612!
        let (s2, _) = await listener.reconcile(token: 2, port: 47612)
        XCTAssertEqual(s2, .listening(address: "100.64.0.1", index: 11, port: 47612))

        // Release the older failure teardown and wait deterministically for stop() + actor settlement!
        stopGate.release()
        await fulfillment(of: [stopResumed], timeout: 15.0)
        let oldStopped = await Self.waitUntil(timeoutSeconds: 15.0) { listenerFactory.created.value[0].isStopped }
        XCTAssertTrue(oldStopped)

        let finalState = await listener.currentState
        XCTAssertEqual(finalState, .listening(address: "100.64.0.1", index: 11, port: 47612))
        XCTAssertTrue(failedTokens.value.isEmpty, "Superseded runtime failure must not publish stale failure")

        await listener.stop()
    }

    func testStalledListenerStartupFailsWithinStartupDeadline() async {
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        listenerFactory.nextSuspendStartUntilStop.withLock { $0 = true }

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(listenerStartupTimeoutMs: 180),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory
        )

        let clock = ContinuousClock()
        let start = clock.now
        let (state, _) = await listener.reconcile(token: 1, port: 47611)
        let elapsed = start.duration(to: clock.now)

        if case .unavailable = state {
            // Expected timeout failure.
        } else {
            XCTFail("Expected .unavailable when listener startup stalls, got \(state)")
        }
        // Startup watchdog uses real Task.sleep inside SignalingListener; strict 1.5 s locally, 5 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(
            elapsed,
            isSlowMachine ? .milliseconds(5_000) : .milliseconds(1_500),
            "Startup deadline must bound stalled start() (elapsed: \(elapsed))"
        )
        XCTAssertTrue(listenerFactory.created.value[0].isStopped)

        await listener.stop()
    }

    func testSupersedingReconcileCancelsInFlightStartupAndWins() async {
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let start1Entered = expectation(description: "first listener start entered")
        listenerFactory.nextSuspendStartUntilStop.withLock { $0 = true }
        listenerFactory.nextOnStartEntered.withLock {
            $0 = { start1Entered.fulfill() }
        }

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory
        )

        let firstTask = Task {
            await listener.reconcile(token: 1, port: 47611)
        }
        await fulfillment(of: [start1Entered], timeout: 10.0)

        // Supersede with a second reconcile on port 47612 (which starts immediately).
        let (secondState, _) = await listener.reconcile(token: 2, port: 47612)
        XCTAssertEqual(secondState, .listening(address: "100.64.0.1", index: 11, port: 47612))

        _ = await firstTask.value
        XCTAssertTrue(listenerFactory.created.value[0].isStopped, "Superseded starting listener must be stopped")
        XCTAssertFalse(listenerFactory.created.value[1].isStopped, "Newer listener must remain active")
        let finalState = await listener.currentState
        XCTAssertEqual(finalState, .listening(address: "100.64.0.1", index: 11, port: 47612))

        await listener.stop()
    }

    func testOlderTeardownAndStartupSuspensionCannotDisableNewerListeningGeneration() async throws {
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let rev = UUID()
        let key = Data(repeating: 0x66, count: 32)
        let serverIP = "100.64.0.1"
        let clientIP = "100.64.0.20"
        let serverRec = PeerRecord(id: idI, revision: rev, name: "iPad", key: key, endpoint: nil)!
        let clientRec = PeerRecord(id: idR, revision: rev, name: "Mac", key: key, endpoint: "\(serverIP):47613")!
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
        ])
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!

        // Subcase A: Older teardown suspends at `markListenerStopped`; a newer reconcile activates a fresh
        // listener generation during that suspension; older teardown resumes AFTER newer listener is `.listening`.
        // The newer listener MUST stay active and accept & complete a full session exchange!
        do {
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let clientStore = InMemoryPairingStore(active: [clientRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let proxy = PausingAdmissionAuthorityProxy(inner: executor)
            let codec = PausingAuthorityServerCodec(inner: CoreServerSignalingCodec(executor: executor), proxy: proxy)
            let listenerFactory = MockTransportListenerFactory()

            let listenerBox = LockedBox<SignalingListener?>(nil)
            let answerSDP = Data("v=0\r\ns=newer-ok-A\r\n".utf8)
            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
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

            // 1. Start generation 1 on port 47611.
            let (s1, _) = await listener.reconcile(token: 1, port: 47611)
            XCTAssertEqual(s1, .listening(address: serverIP, index: 11, port: 47611))

            // 2. Arm one-shot pause inside `markListenerStopped` so reconcile 2 suspends during teardown!
            let stopPausedExp = expectation(description: "Older teardown paused at markListenerStopped")
            let releaseStop = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            await proxy.pauseNextMarkListenerStopped {
                await withCheckedContinuation { cont in
                    releaseStop.withLock { $0 = cont }
                    stopPausedExp.fulfill()
                }
            }

            let olderTeardownTask = Task {
                await listener.reconcile(token: 2, port: 47612)
            }
            await fulfillment(of: [stopPausedExp], timeout: 10.0)

            // 3. While older teardown is suspended at `markListenerStopped`, a newer reconcile activates port 47613!
            let (s3, _) = await listener.reconcile(token: 3, port: 47613)
            XCTAssertEqual(s3, .listening(address: serverIP, index: 11, port: 47613))
            let newerTransport = try XCTUnwrap(listenerFactory.created.value.last)

            // 4. Resume older teardown and let it complete.
            releaseStop.withLock { c in let r = c; c = nil; return r }?.resume()
            _ = await olderTeardownTask.value

            // 5. Verify newer listener STILL says `.listening(47613)` AND accepts a full connection!
            let stateAfter = await listener.currentState
            XCTAssertEqual(stateAfter, .listening(address: serverIP, index: 11, port: 47613))
            XCTAssertFalse(newerTransport.isStopped)

            let loop = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: clientIP, remote: serverIP, index: 12),
                serverBoundary: LinkBoundary(local: serverIP, remote: clientIP, index: 11)
            )
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    newerTransport.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let clientCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            guard case .success(let ch) = await client.openSession(host: serverIP, port: 47613, codec: clientCodec) else {
                XCTFail("Newer .listening generation must accept connections after older teardown resumed")
                await listener.stop()
                return
            }
            let negRes = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offerA\r\n".utf8))
            XCTAssertEqual(negRes, .success(answerSDP))

            await listener.stop()
        }

        // Subcase B: Older startup suspends at `activateListener`; a newer reconcile starts and activates
        // generation 2 during that suspension; older startup resumes AFTER generation 2 is `.listening`.
        // Older startup MUST NOT overwrite generation 2's quota or authority state!
        do {
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let clientStore = InMemoryPairingStore(active: [clientRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let proxy = PausingAdmissionAuthorityProxy(inner: executor)
            let codec = PausingAuthorityServerCodec(inner: CoreServerSignalingCodec(executor: executor), proxy: proxy)
            let listenerFactory = MockTransportListenerFactory()

            let listenerBox = LockedBox<SignalingListener?>(nil)
            let answerSDP = Data("v=0\r\ns=newer-ok-B\r\n".utf8)
            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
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

            // 1. Arm one-shot pause inside `activateListener` for reconcile 1!
            let activatePausedExp = expectation(description: "Older startup paused at activateListener")
            let releaseActivate = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            await proxy.pauseNextActivateListener {
                await withCheckedContinuation { cont in
                    releaseActivate.withLock { $0 = cont }
                    activatePausedExp.fulfill()
                }
            }

            let olderStartupTask = Task {
                await listener.reconcile(token: 1, port: 47611)
            }
            await fulfillment(of: [activatePausedExp], timeout: 10.0)

            // 2. While older startup is suspended at `activateListener`, newer reconcile starts port 47613!
            let (s2, _) = await listener.reconcile(token: 2, port: 47613)
            XCTAssertEqual(s2, .listening(address: serverIP, index: 11, port: 47613))
            let newerTransport = try XCTUnwrap(listenerFactory.created.value.last)

            // 3. Resume older startup and let it finish.
            releaseActivate.withLock { c in let r = c; c = nil; return r }?.resume()
            _ = await olderStartupTask.value

            // 4. Verify newer listener STILL says `.listening(47613)` AND accepts a full connection!
            let stateAfter = await listener.currentState
            XCTAssertEqual(stateAfter, .listening(address: serverIP, index: 11, port: 47613))
            XCTAssertFalse(newerTransport.isStopped)

            let loop = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: clientIP, remote: serverIP, index: 12),
                serverBoundary: LinkBoundary(local: serverIP, remote: clientIP, index: 11)
            )
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    newerTransport.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            let clientCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            guard case .success(let ch) = await client.openSession(host: serverIP, port: 47613, codec: clientCodec) else {
                XCTFail("Newer .listening generation must accept connections after older startup resumed")
                await listener.stop()
                return
            }
            let negRes = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offerB\r\n".utf8))
            XCTAssertEqual(negRes, .success(answerSDP))

            await listener.stop()
        }
    }

    func testLateServerWriteNeverExtendsFrameWaitDeadline() async {
        // Driven on VirtualSignalingClock so Challenge write delay (220 ms) and remaining Offer wait (100 ms)
        // prove exact 320 ms deadline enforcement with zero wall-clock upper bound.
        let clock = VirtualSignalingClock()
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(identity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let codec = FakeServerCodec(clock: clock, waitTimeoutOverrideMs: 320)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 5_000),
            codec: codec,
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock
        )
        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        // Challenge write takes 220 ms; Core FrameWait deadline for Offer is 320 ms; Offer never arrives.
        let conn = VirtualConnectConnection(
            index: 0,
            remoteIPv4Hint: "100.64.0.20",
            plan: .immediate(.success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11))),
            clock: clock,
            incomingFrames: [(delayMs: 0, result: .success(makeFakeHelloFrame()))],
            writeDelayMs: 220
        )

        mockListener.accept(conn)
        // 1. Wait until Challenge write is parked on virtual clock at t = 220 ms, then advance to 220 ms.
        let writeParked = await Self.waitUntil(timeoutSeconds: 15.0) { conn.hasActiveIOWaiter && clock.nextDueMs() == 220 }
        XCTAssertTrue(writeParked, "Expected Challenge write to schedule at t = 220 ms")
        clock.advanceAndFire(to: 220)

        // 2. Wait until Offer readFrame is parked with deducted 100 ms timeout (due at t = 320 ms), then advance to 320 ms.
        let readParked = await Self.waitUntil(timeoutSeconds: 15.0) { conn.readTimeoutMsHistory.count >= 2 && clock.nextDueMs() == 320 }
        XCTAssertTrue(readParked, "Expected Offer readFrame to schedule at exact t = 320 ms")
        clock.advanceAndFire(to: 320)

        let closed = await Self.waitUntil(timeoutSeconds: 15.0) { conn.isClosedSnapshot }
        XCTAssertTrue(closed)
        XCTAssertEqual(clock.nowMs(), 320, "Late Challenge write (220 ms) must not extend 320 ms Offer deadline")
        // First readFrame is Hello (full frameWaitTimeoutMs); Offer readFrame must deduct the 220 ms Challenge write.
        let offerReadTimeouts = Array(conn.readTimeoutMsHistory.dropFirst())
        XCTAssertEqual(offerReadTimeouts, [100], "Offer read timeout must deduct 220 ms Challenge write from 320 ms deadline")
        let reportedTimeout = await Self.waitUntil(timeoutSeconds: 15.0) { !codec.timedOutWaitTokens.value.isEmpty }
        XCTAssertTrue(reportedTimeout)
        XCTAssertEqual(codec.timedOutWaitTokens.value, [1])

        await listener.stop()
    }

    func testSupersededReconcileCannotTearDownOrReportAfterAnyAwait() async throws {
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let rev = UUID()
        let key = Data(repeating: 0x67, count: 32)
        let serverIP = "100.64.0.1"
        let clientIP = "100.64.0.20"
        let serverRec = PeerRecord(id: idI, revision: rev, name: "iPad", key: key, endpoint: nil)!
        let clientRec = PeerRecord(id: idR, revision: rev, name: "Mac", key: key, endpoint: "\(serverIP):47612")!
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let clientInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
        ])
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!

        // Subcase A: Reconcile 1 suspends at the very first await (`attachListenerHooks`).
        // Reconcile 2 finishes and starts port 47612 while Reconcile 1 is suspended.
        // When Reconcile 1 resumes, it MUST NOT tear down 47612, start 47611, or report token 1.
        do {
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let proxy = PausingAdmissionAuthorityProxy(inner: executor)
            let codec = PausingAuthorityServerCodec(inner: CoreServerSignalingCodec(executor: executor), proxy: proxy)
            let listenerFactory = MockTransportListenerFactory()
            let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])

            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onStateChange: { tok, st, _ in
                        stateEvents.withLock { $0.append((tok, st)) }
                    }
                )
            )

            let hooksPausedExp = expectation(description: "Reconcile 1 paused at attachListenerHooks")
            let releaseHooks = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            await proxy.pauseNextAttachListenerHooks {
                await withCheckedContinuation { cont in
                    releaseHooks.withLock { $0 = cont }
                    hooksPausedExp.fulfill()
                }
            }

            let r1Task = Task { await listener.reconcile(token: 1, port: 47611) }
            await fulfillment(of: [hooksPausedExp], timeout: 10.0)

            let r2Task = Task { await listener.reconcile(token: 2, port: 47612) }
            // Wait deterministically for r2 to enter `beginReconcile(token: 2)` (advancing
            // reconcileGeneration to 2 and superseding r1) before releasing the shared hooks task.
            let r2Superseded = await Self.waitUntil(timeoutSeconds: 10.0) {
                await listener.currentReconcileGeneration >= 2
            }
            XCTAssertTrue(r2Superseded, "Reconcile 2 must enter beginReconcile and supersede reconcile 1")
            releaseHooks.withLock { c in let r = c; c = nil; return r }?.resume()

            let (s2, _) = await r2Task.value
            _ = await r1Task.value
            XCTAssertEqual(s2, .listening(address: serverIP, index: 11, port: 47612))
            let finalState = await listener.currentState
            XCTAssertEqual(finalState, .listening(address: serverIP, index: 11, port: 47612), "Subcase A: superseded reconcile 1 must not override reconcile 2")
            XCTAssertFalse(stateEvents.value.contains(where: { $0.0 == 1 }), "Subcase A: superseded reconcile 1 must never report state")
            await listener.stop()
        }

        // Subcase B: Reconcile 1 fails identity and suspends at `installIdentityFailure`.
        // Reconcile 2 succeeds and activates port 47612 while Reconcile 1 is suspended.
        // When Reconcile 1 resumes, it MUST NOT tear down 47612 or report unavailable.
        do {
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let clientStore = InMemoryPairingStore(active: [clientRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let proxy = PausingAdmissionAuthorityProxy(inner: executor)
            let codec = PausingAuthorityServerCodec(inner: CoreServerSignalingCodec(executor: executor), proxy: proxy)
            let listenerFactory = MockTransportListenerFactory()
            let idProvider = StubIdentityProvider(
                defaultResponse: .success(identity),
                queuedResponses: [.failure(TailscaleIdentityError.notRunning("Stopped"))]
            )
            let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])
            let listenerBox = LockedBox<SignalingListener?>(nil)
            let answerSDP = Data("v=0\r\ns=subcase-B\r\n".utf8)
            let listener = SignalingListener(
                codec: codec,
                identityProvider: idProvider,
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onStateChange: { tok, st, _ in stateEvents.withLock { $0.append((tok, st)) } },
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        Task {
                            _ = await listenerBox.value?.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: answerSDP) { _ in .commit }
                        }
                    }
                )
            )
            listenerBox.withLock { $0 = listener }

            let failPausedExp = expectation(description: "Reconcile 1 paused after installIdentityFailure")
            let releaseFail = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            await proxy.pauseNextInstallIdentityFailureAfter {
                await withCheckedContinuation { cont in
                    releaseFail.withLock { $0 = cont }
                    failPausedExp.fulfill()
                }
            }

            let r1Task = Task { await listener.reconcile(token: 1, port: 47611) }
            await fulfillment(of: [failPausedExp], timeout: 10.0)

            let (s2, _) = await listener.reconcile(token: 2, port: 47612)
            XCTAssertEqual(s2, .listening(address: serverIP, index: 11, port: 47612))
            let liveTransport = try XCTUnwrap(listenerFactory.created.value.last)

            releaseFail.withLock { c in let r = c; c = nil; return r }?.resume()
            _ = await r1Task.value

            let finalState = await listener.currentState
            XCTAssertEqual(finalState, .listening(address: serverIP, index: 11, port: 47612), "Subcase B: superseded identity failure must not tear down newer listener")
            XCTAssertFalse(liveTransport.isStopped, "Subcase B: newer transport must remain running")
            XCTAssertFalse(stateEvents.value.contains(where: { $0.0 == 1 }), "Subcase B: superseded reconcile 1 must never report state")

            // Prove newer listener still accepts a full session exchange!
            let loop = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: clientIP, remote: serverIP, index: 12),
                serverBoundary: LinkBoundary(local: serverIP, remote: clientIP, index: 11)
            )
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    liveTransport.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            guard case .success(let ch) = await client.openSession(
                host: serverIP,
                port: 47612,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            ) else {
                XCTFail("Subcase B: newer listener must still accept connections")
                await listener.stop()
                return
            }
            let neg = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offerB\r\n".utf8))
            XCTAssertEqual(neg, .success(answerSDP))
            await listener.stop()
        }

        // Subcase C: Reconcile 1 receives `.superseded(currentIdentity: nil)` from `installReconcileIdentity`,
        // paused before returning while Reconcile 3 succeeds and starts port 47612.
        // When Reconcile 1 resumes, it MUST NOT tear down 47612 or report unavailable.
        do {
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let proxy = PausingAdmissionAuthorityProxy(inner: executor)
            let codec = PausingAuthorityServerCodec(inner: CoreServerSignalingCodec(executor: executor), proxy: proxy)
            let listenerFactory = MockTransportListenerFactory()
            let idProvider = StubIdentityProvider(
                defaultResponse: .success(identity),
                queuedResponses: [
                    .success(identity), // Reconcile 1 (queryGen 1)
                    .failure(TailscaleIdentityError.notRunning("Transient")), // Reconcile 2 (queryGen 2 -> nil identity)
                    .success(identity), // Reconcile 3 (queryGen 3 -> listening)
                ]
            )
            let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])
            let listener = SignalingListener(
                codec: codec,
                identityProvider: idProvider,
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onStateChange: { tok, st, _ in stateEvents.withLock { $0.append((tok, st)) } }
                )
            )

            let beforeInstallExp = expectation(description: "Reconcile 1 paused before installReconcileIdentity")
            let releaseBeforeInstall = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            let afterInstallExp = expectation(description: "Reconcile 1 paused after superseded(nil) installReconcileIdentity")
            let releaseAfterInstall = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            await proxy.pauseNextInstallReconcileIdentity(
                before: {
                    await withCheckedContinuation { cont in
                        releaseBeforeInstall.withLock { $0 = cont }
                        beforeInstallExp.fulfill()
                    }
                },
                after: {
                    await withCheckedContinuation { cont in
                        releaseAfterInstall.withLock { $0 = cont }
                        afterInstallExp.fulfill()
                    }
                }
            )

            let r1Task = Task { await listener.reconcile(token: 1, port: 47611) }
            await fulfillment(of: [beforeInstallExp], timeout: 10.0)

            // Reconcile 2 installs identity failure (queryGen 2 -> currentIdentity = nil).
            let (s2, _) = await listener.reconcile(token: 2, port: 47611)
            if case .unavailable = s2 { } else { XCTFail("Expected unavailable from reconcile 2, got \(s2)") }

            // Let Reconcile 1 execute installReconcileIdentity(1) -> gets `.superseded(currentIdentity: nil)` and pauses!
            releaseBeforeInstall.withLock { c in let r = c; c = nil; return r }?.resume()
            await fulfillment(of: [afterInstallExp], timeout: 10.0)

            // Reconcile 3 succeeds and starts listening on 47612!
            let (s3, _) = await listener.reconcile(token: 3, port: 47612)
            XCTAssertEqual(s3, .listening(address: serverIP, index: 11, port: 47612))
            let liveTransport = try XCTUnwrap(listenerFactory.created.value.last)

            // Release Reconcile 1 -> MUST NOT tear down 47612!
            releaseAfterInstall.withLock { c in let r = c; c = nil; return r }?.resume()
            _ = await r1Task.value

            let finalState = await listener.currentState
            XCTAssertEqual(finalState, .listening(address: serverIP, index: 11, port: 47612), "Subcase C: superseded(nil) reconcile must not tear down newer listener")
            XCTAssertFalse(liveTransport.isStopped, "Subcase C: newer transport must remain running")
            XCTAssertFalse(stateEvents.value.contains(where: { $0.0 == 1 }), "Subcase C: superseded reconcile 1 must never report state")
            await listener.stop()
        }

        // Subcase D: Reconcile 2 (same port) suspends at `isListenerActive`.
        // While suspended, Reconcile 3 rebinds to port 47612 so `isListenerActive` returns `false`.
        // When Reconcile 2 resumes, it MUST NOT fall through to teardown or tear down 47612!
        do {
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let clientStore = InMemoryPairingStore(active: [clientRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let proxy = PausingAdmissionAuthorityProxy(inner: executor)
            let codec = PausingAuthorityServerCodec(inner: CoreServerSignalingCodec(executor: executor), proxy: proxy)
            let listenerFactory = MockTransportListenerFactory()
            let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])
            let listenerBox = LockedBox<SignalingListener?>(nil)
            let answerSDP = Data("v=0\r\ns=subcase-D\r\n".utf8)
            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onStateChange: { tok, st, _ in stateEvents.withLock { $0.append((tok, st)) } },
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        Task {
                            _ = await listenerBox.value?.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: answerSDP) { _ in .commit }
                        }
                    }
                )
            )
            listenerBox.withLock { $0 = listener }

            let (s1, _) = await listener.reconcile(token: 1, port: 47611)
            XCTAssertEqual(s1, .listening(address: serverIP, index: 11, port: 47611))

            let isActivePausedExp = expectation(description: "Reconcile 2 paused at isListenerActive")
            let releaseIsActive = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            await proxy.pauseNextIsListenerActive {
                await withCheckedContinuation { cont in
                    releaseIsActive.withLock { $0 = cont }
                    isActivePausedExp.fulfill()
                }
            }

            let r2Task = Task { await listener.reconcile(token: 2, port: 47611) }
            await fulfillment(of: [isActivePausedExp], timeout: 10.0)

            // Reconcile 3 rebinds to port 47612 while Reconcile 2 is paused before `isListenerActive`!
            let (s3, _) = await listener.reconcile(token: 3, port: 47612)
            XCTAssertEqual(s3, .listening(address: serverIP, index: 11, port: 47612))
            let liveTransport = try XCTUnwrap(listenerFactory.created.value.last)

            // Release Reconcile 2: `isListenerActive(gen1, 47611)` returns `false`!
            // Reconcile 2 MUST check reconcileGeneration immediately and exit WITHOUT tearing down 47612!
            releaseIsActive.withLock { c in let r = c; c = nil; return r }?.resume()
            _ = await r2Task.value

            let finalState = await listener.currentState
            XCTAssertEqual(finalState, .listening(address: serverIP, index: 11, port: 47612), "Subcase D: superseded reconcile after isListenerActive==false must not tear down newer listener")
            XCTAssertFalse(liveTransport.isStopped, "Subcase D: newer transport must remain running")
            XCTAssertFalse(stateEvents.value.contains(where: { $0.0 == 2 }), "Subcase D: superseded reconcile 2 must never report state")

            let loop = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: clientIP, remote: serverIP, index: 12),
                serverBoundary: LinkBoundary(local: serverIP, remote: clientIP, index: 11)
            )
            let client = SignalingClient(
                interfaceProvider: clientInterfaces,
                connectionFactory: MockTransportClientFactory { _, _, _ in
                    liveTransport.accept(loop.server)
                    return loop.client
                },
                clock: clock
            )
            guard case .success(let ch) = await client.openSession(
                host: serverIP,
                port: 47612,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: clientRec, store: clientStore, clock: clock)
            ) else {
                XCTFail("Subcase D: newer listener must still accept connections")
                await listener.stop()
                return
            }
            let neg = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=offerD\r\n".utf8))
            XCTAssertEqual(neg, .success(answerSDP))
            await listener.stop()
        }
    }

    func testStartupCompletionAfterExecutorStopOrRuntimeFailureDiscardsSilentlyAndClosesSocket() async throws {
        // Gated transport listener whose `start()` suspends on a gate and returns `.success(())`
        // when released (opening its socket on completion), even if `stop()` was already called
        // earlier during teardown — modeling a concurrent bind/start completion racing teardown.
        final class GatedStartupTransportListener: SignalingTransportListener, @unchecked Sendable {
            private struct State {
                var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
                var onRuntimeFailure: (@Sendable (String) -> Void)?
                var startContinuation: CheckedContinuation<Result<Void, SignalingBindError>, Never>?
                var pendingStartResult: Result<Void, SignalingBindError>?
                var startReturned = false
                var socketOpen = false
                var stopCallsTotal = 0
                var stopCallsAfterStartReturned = 0
                var onStopEntered: (@Sendable () -> Void)?
            }

            private let onStartEntered: @Sendable () -> Void
            private let state: LockedBox<State>

            var socketOpen: Bool { state.value.socketOpen }
            var stopCallsTotal: Int { state.value.stopCallsTotal }
            var stopCallsAfterStartReturned: Int { state.value.stopCallsAfterStartReturned }

            init(
                onStartEntered: @escaping @Sendable () -> Void,
                onFirstStopEntered: (@Sendable () -> Void)? = nil
            ) {
                self.onStartEntered = onStartEntered
                self.state = LockedBox(State(onStopEntered: onFirstStopEntered))
            }

            func start(
                onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
                onRuntimeFailure: @escaping @Sendable (String) -> Void
            ) async -> Result<Void, SignalingBindError> {
                state.withLock { s in
                    s.onNewConnection = onNewConnection
                    s.onRuntimeFailure = onRuntimeFailure
                }
                onStartEntered()
                let result = await withCheckedContinuation { cont in
                    let immediate: Result<Void, SignalingBindError>? = state.withLock { s in
                        if let pending = s.pendingStartResult {
                            s.pendingStartResult = nil
                            return pending
                        }
                        s.startContinuation = cont
                        return nil
                    }
                    if let immediate {
                        cont.resume(returning: immediate)
                    }
                }
                state.withLock { s in
                    s.startReturned = true
                    if case .success = result {
                        s.socketOpen = true
                    }
                }
                return result
            }

            func releaseStart(_ result: Result<Void, SignalingBindError>) {
                let cont = state.withLock { s -> CheckedContinuation<Result<Void, SignalingBindError>, Never>? in
                    if let c = s.startContinuation {
                        s.startContinuation = nil
                        return c
                    }
                    s.pendingStartResult = result
                    return nil
                }
                cont?.resume(returning: result)
            }

            func injectRuntimeFailure(_ reason: String) {
                let handler = state.withLock { $0.onRuntimeFailure }
                handler?(reason)
            }

            func accept(_ connection: any SignalingConnection) {
                let handler = state.withLock { $0.onNewConnection }
                handler?(connection)
            }

            func stop() async {
                let onStop = state.withLock { s -> (@Sendable () -> Void)? in
                    s.stopCallsTotal += 1
                    if s.startReturned {
                        s.stopCallsAfterStartReturned += 1
                        s.socketOpen = false
                    }
                    let cb = s.onStopEntered
                    s.onStopEntered = nil
                    return cb
                }
                onStop?()
            }
        }

        final class SingleGatedListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
            let listener: GatedStartupTransportListener
            init(_ listener: GatedStartupTransportListener) { self.listener = listener }
            func makeListener(
                localAddress: String,
                interfaceName: String,
                interfaceIndex: UInt32,
                port: UInt16
            ) throws -> any SignalingTransportListener {
                listener
            }
        }

        let clock = ContinuousSignalingClock()
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let serverIP = "100.64.0.1"
        let clientIP = "100.64.0.20"
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!
        let serverInterfaces = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])

        // Subcase A: `executor.stop()` runs while `transport.start()` is suspended, and `handleAuthorityStopped`
        // completes teardown before `transport.start()` resumes with `.success(())`.
        // Startup completion MUST discard `.success(())` silently (no `.listening` published) and close its socket.
        do {
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: InMemoryPairingStore(), clock: clock)
            let startEntered = expectation(description: "Subcase A: transport.start entered")
            let teardownStoppedTransport = expectation(description: "Subcase A: handleAuthorityStopped stopped transport")
            let gatedTransport = GatedStartupTransportListener(
                onStartEntered: { startEntered.fulfill() },
                onFirstStopEntered: { teardownStoppedTransport.fulfill() }
            )
            let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])
            let listener = SignalingListener(
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: SingleGatedListenerFactory(gatedTransport),
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onStateChange: { tok, st, _ in
                        stateEvents.withLock { $0.append((tok, st)) }
                    }
                )
            )

            let reconcileTask = Task { await listener.reconcile(token: 1, port: 47611) }
            await fulfillment(of: [startEntered], timeout: 10.0)

            await executor.stop()
            await fulfillment(of: [teardownStoppedTransport], timeout: 10.0)

            gatedTransport.releaseStart(.success(()))
            let (returnedState, _) = await reconcileTask.value

            let finalState = await listener.currentState
            XCTAssertTrue(
                stateEvents.value.isEmpty,
                "Subcase A: stale startup completion after executor.stop() must discard silently without publishing state, got \(stateEvents.value)"
            )
            XCTAssertEqual(finalState, .stopped, "Subcase A: listener must remain .stopped after executor.stop()")
            XCTAssertEqual(returnedState, .stopped, "Subcase A: reconcile return must not report .listening")
            XCTAssertFalse(gatedTransport.socketOpen, "Subcase A: late-opened socket must be closed on discard")
            XCTAssertGreaterThanOrEqual(
                gatedTransport.stopCallsAfterStartReturned,
                1,
                "Subcase A: discard path must call transport.stop() after start() returned to close its socket"
            )

            let probeConn = MockSignalingConnection(
                remoteIPv4Hint: clientIP,
                boundaryResult: .success(LinkBoundary(local: serverIP, remote: clientIP, index: 11))
            )
            gatedTransport.accept(probeConn)
            XCTAssertTrue(probeConn.isClosedSnapshot, "Subcase A: deactivated generation must reject connections")
            await listener.stop()
        }

        // Subcase B: Runtime failure (`onRuntimeFailure`) fires while `transport.start()` is suspended.
        // Startup completion MUST discard `.success(())` silently (must not publish `.listening` or
        // overwrite `.unavailable`) and close its socket.
        do {
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: InMemoryPairingStore(), clock: clock)
            let startEntered = expectation(description: "Subcase B: transport.start entered")
            let failureReported = expectation(description: "Subcase B: onListenerFailed fired")
            let gatedTransport = GatedStartupTransportListener(
                onStartEntered: { startEntered.fulfill() }
            )
            let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])
            let failedTokens = LockedBox<[UInt64]>([])
            let listener = SignalingListener(
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: SingleGatedListenerFactory(gatedTransport),
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onStateChange: { tok, st, _ in
                        stateEvents.withLock { $0.append((tok, st)) }
                    },
                    onListenerFailed: { tok in
                        failedTokens.withLock { $0.append(tok) }
                        failureReported.fulfill()
                    }
                )
            )

            let reconcileTask = Task { await listener.reconcile(token: 1, port: 47611) }
            await fulfillment(of: [startEntered], timeout: 10.0)

            gatedTransport.injectRuntimeFailure("ENETDOWN")
            await fulfillment(of: [failureReported], timeout: 10.0)

            gatedTransport.releaseStart(.success(()))
            let (returnedState, _) = await reconcileTask.value

            let finalState = await listener.currentState
            XCTAssertTrue(
                stateEvents.value.isEmpty,
                "Subcase B: stale startup completion after runtime failure must discard silently without publishing .listening, got \(stateEvents.value)"
            )
            XCTAssertEqual(failedTokens.value, [1])
            if case .unavailable(let msg) = finalState {
                XCTAssertTrue(msg.contains("ENETDOWN"), "Unexpected unavailable message: \(msg)")
            } else {
                XCTFail("Subcase B: listener must remain .unavailable after runtime failure, got \(finalState)")
            }
            if case .listening = returnedState {
                XCTFail("Subcase B: reconcile return must not report .listening after runtime failure")
            }
            XCTAssertFalse(gatedTransport.socketOpen, "Subcase B: late-opened socket must be closed on discard")
            XCTAssertGreaterThanOrEqual(
                gatedTransport.stopCallsAfterStartReturned,
                1,
                "Subcase B: discard path must call transport.stop() after start() returned to close its socket"
            )

            let probeConn = MockSignalingConnection(
                remoteIPv4Hint: clientIP,
                boundaryResult: .success(LinkBoundary(local: serverIP, remote: clientIP, index: 11))
            )
            gatedTransport.accept(probeConn)
            XCTAssertTrue(probeConn.isClosedSnapshot, "Subcase B: deactivated generation must reject connections")
            await listener.stop()
        }

        // Subcase C: `executor.stop()` runs (synchronously setting `generation.isActive = false` via
        // `onAuthorityStopped`) and `transport.start()` immediately resolves with `.success(())`
        // (potentially BEFORE `handleAuthorityStopped` clears `startingGeneration`).
        // Must still discard silently and close its socket!
        do {
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: InMemoryPairingStore(), clock: clock)
            let startEntered = expectation(description: "Subcase C: transport.start entered")
            let gatedTransport = GatedStartupTransportListener(
                onStartEntered: { startEntered.fulfill() }
            )
            let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])
            let listener = SignalingListener(
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: serverInterfaces,
                listenerFactory: SingleGatedListenerFactory(gatedTransport),
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onStateChange: { tok, st, _ in
                        stateEvents.withLock { $0.append((tok, st)) }
                    }
                )
            )

            let reconcileTask = Task { await listener.reconcile(token: 1, port: 47611) }
            await fulfillment(of: [startEntered], timeout: 10.0)

            await executor.stop()
            gatedTransport.releaseStart(.success(()))
            let (returnedState, _) = await reconcileTask.value

            let finalState = await listener.currentState
            XCTAssertTrue(
                stateEvents.value.isEmpty,
                "Subcase C: startup completion after synchronous deactivation must discard silently, got \(stateEvents.value)"
            )
            if case .listening = finalState {
                XCTFail("Subcase C: listener must not be .listening after executor.stop()")
            }
            if case .listening = returnedState {
                XCTFail("Subcase C: reconcile return must not be .listening after executor.stop()")
            }
            XCTAssertFalse(gatedTransport.socketOpen, "Subcase C: late-opened socket must be closed on discard")
            XCTAssertGreaterThanOrEqual(gatedTransport.stopCallsAfterStartReturned, 1)
            await listener.stop()
        }
    }

    func testStaleRevisionDuringAnswerSendsRejectPlainAndCompletesRepliedWithNotRecognised() async throws {
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let key1 = Data(repeating: 0x11, count: 32)
        let key2 = Data(repeating: 0x22, count: 32)
        let rev1 = UUID()

        let serverRecord1 = PeerRecord(id: idI, revision: rev1, name: "iPad", key: key1, endpoint: nil)!
        let clientRecord1 = PeerRecord(id: idR, revision: rev1, name: "Mac", key: key1, endpoint: "100.64.0.1:47611")!

        let serverStore = InMemoryPairingStore(active: [serverRecord1])
        let credentialChangedExp = expectation(description: "onCredentialChanged delivered synchronously")
        let credentialChanges = LockedBox<[(active: UUID?, invalidated: [UUID])]>([])
        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "Mac",
            store: serverStore,
            clock: clock,
            callbacks: CoreServerCallbacks(
                onCredentialChanged: { active, invalidated in
                    credentialChanges.withLock { $0.append((active, invalidated)) }
                    credentialChangedExp.fulfill()
                }
            )
        )

        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let offerExp = expectation(description: "Offer admitted under rev1")
        let cancelledExp = expectation(description: "rev1 ticket immediately cancelled on replaceCredential")
        let heldOffer = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let cancelledTickets = LockedBox<[UUID]>([])
        let repliedCount = LockedBox<Int>(0)

        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, revision, session, _, _ in
                    XCTAssertEqual(revision, rev1)
                    heldOffer.withLock { $0 = (linkID, ticket, session) }
                    offerExp.fulfill()
                },
                onTicketCancelled: { _, ticket in
                    cancelledTickets.withLock { $0.append(ticket) }
                    cancelledExp.fulfill()
                },
                onReplied: { _, _, _ in
                    repliedCount.withLock { $0 += 1 }
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12)
        let serverBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let pair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)

        let client = SignalingClient(
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: "100.64.0.20"),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(pair.server)
                return pair.client
            },
            clock: clock
        )

        let clientStore = InMemoryPairingStore(active: [clientRecord1])
        let clientCodec = CoreClientSessionCodec(localID: idI, pinnedPeer: clientRecord1, store: clientStore, clock: clock)
        guard case .success(let channel) = await client.openSession(host: "100.64.0.1", port: 47611, codec: clientCodec) else {
            XCTFail("Expected openSession to succeed under rev1")
            await listener.stop()
            return
        }

        let negotiateTask = Task {
            await channel.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=-\r\n".utf8))
        }
        await fulfillment(of: [offerExp], timeout: 10.0)
        let held = try XCTUnwrap(heldOffer.value)

        // Replace active credential through the transactional executor operation (which generates a fresh revision)
        // BEFORE requesting any Answer!
        let rev2 = try await executor.replaceCredential(id: idI, name: "iPad", key: key2)
        XCTAssertNotEqual(rev2, rev1)
        await fulfillment(of: [cancelledExp, credentialChangedExp], timeout: 10.0)

        // 1. IMMEDIATE invalidation BEFORE commitAnswer is ever requested:
        //    ticket cancelled, onCredentialChanged delivered, RejectPlain(1) sent on the wire!
        XCTAssertEqual(cancelledTickets.value, [held.ticket])
        XCTAssertEqual(credentialChanges.value.count, 1)
        XCTAssertEqual(credentialChanges.value.first?.active, rev2)
        XCTAssertEqual(credentialChanges.value.first?.invalidated, [rev1])
        let remainingTickets = await listener.pendingTicketCount
        XCTAssertEqual(remainingTickets, 0)
        XCTAssertEqual(pair.server.sentFrames.last?.frame, WireFrame(type: .rejectPlain, body: Data([1])))
        let clientOutcome = await negotiateTask.value
        XCTAssertEqual(clientOutcome, .failure(.notRecognised))

        // 2. Racing Receiver commitAnswer for the dead rev1 ticket MUST fail closed with .notRecognised
        //    WITHOUT running the commit closure and WITHOUT emitting a stale onReplied for a dead ticket!
        let commitCalled = LockedBox<Bool>(false)
        let replyReturn = await listener.commitAnswer(
            linkID: held.linkID,
            ticket: held.ticket,
            session: held.session,
            sdp: Data("v=0\r\ns=ans\r\n".utf8)
        ) { _ in
            commitCalled.withLock { $0 = true }
            return .commit
        }
        XCTAssertFalse(commitCalled.value, "Receiver commit closure must NOT run for an invalidated ticket")
        if case .failure(let err) = replyReturn {
            XCTAssertEqual(err, .notRecognised)
        } else {
            XCTFail("Expected commitAnswer() to fail with .notRecognised after replaceCredential")
        }
        XCTAssertEqual(repliedCount.value, 0, "Dead cancelled ticket must not emit onReplied")

        await listener.stop()
    }

    func testPairingResponderCancelAbortAndNoPostPairDoneReject() async throws {
        // Driven on VirtualSignalingClock so code cancellation proves immediate live exchange closure
        // at unchanged virtual time instead of asserting a < 500 ms wall-clock bound.
        let clock = VirtualSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let serverStore = InMemoryPairingStore()
        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
        let code = try PairingCode.parse("0123-4567-89AB")
        _ = try await executor.issuePairingCode(explicitCode: code)

        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock
        )
        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12)
        let serverBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let endpoint = try PairingEndpoint(host: "100.64.0.1", port: 47611)

        // 1. Code cancellation immediately closes the live pairing TCP stream while waiting for PairConfirmI.
        let pair1 = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary, clock: clock)
        mockListener.accept(pair1.server)

        var init1 = PairingInitiator(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: InMemoryPairingStore())
        guard case .sendFrame(let initBytes1, _) = init1.start(nowMs: clock.nowMs()),
              let initFrame1 = try? FrameCodec.decodeSingle(initBytes1)
        else {
            XCTFail("Expected PairInit")
            return
        }
        _ = await pair1.client.writeFrame(initFrame1, isFinal: false, timeoutMs: 10_000)
        guard case .success(let resp1) = await pair1.client.readFrame(timeoutMs: 10_000) else {
            XCTFail("Expected PairResp")
            return
        }
        XCTAssertEqual(resp1.rawType, FrameType.pairResp.rawValue)

        let activeEx = await executor.activePairingExchangeID
        XCTAssertEqual(activeEx, pair1.server.connectionID)

        let cancelStart = clock.nowMs()
        await executor.cancelPairingCode()
        // Peer reading for next event observes immediate closure at unchanged virtual time (NOT waiting 5 s)!
        let afterCancelRead = await pair1.client.readFrame(timeoutMs: 10_000)
        XCTAssertEqual(afterCancelRead, .failure(.cancelled))
        XCTAssertEqual(clock.nowMs(), cancelStart, "Cancelling pairing code must immediately close live TCP exchange without advancing virtual time")
        XCTAssertTrue(pair1.server.isClosedSnapshot)
        let activeAfterCancel = await executor.activePairingExchangeID
        XCTAssertNil(activeAfterCancel)

        // 2. Transport abort before code consumption (awaiting PairConfirmI) releases admission, keeps code, counts 1 failure.
        _ = try await executor.issuePairingCode(explicitCode: code)
        let pair2 = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        mockListener.accept(pair2.server)
        var init2 = PairingInitiator(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: InMemoryPairingStore())
        guard case .sendFrame(let initBytes2, _) = init2.start(nowMs: clock.nowMs()),
              let initFrame2 = try? FrameCodec.decodeSingle(initBytes2)
        else {
            XCTFail("Expected PairInit")
            return
        }
        _ = await pair2.client.writeFrame(initFrame2, isFinal: false, timeoutMs: 10_000)
        guard case .success = await pair2.client.readFrame(timeoutMs: 10_000) else {
            XCTFail("Expected PairResp")
            return
        }
        pair2.client.close() // Drop TCP mid-exchange before PairConfirmI!
        let exchangeReleased = await Self.waitUntil(timeoutSeconds: 10.0) {
            guard await executor.activePairingExchangeID == nil else { return false }
            return await listener.pendingConnectionCount == 0
        }
        XCTAssertTrue(exchangeReleased, "Abort must release pairing admission promptly")

        let activeAfterAbort = await executor.activePairingExchangeID
        let hasCodeAfterAbort = await executor.hasActivePairingCode
        let failuresAfterAbort = await executor.pairingFailureCount(forSource: "100.64.0.20")
        XCTAssertNil(activeAfterAbort, "Abort must release pairing admission immediately")
        XCTAssertTrue(hasCodeAfterAbort, "Abort before code consumption must preserve active code")
        XCTAssertEqual(failuresAfterAbort, 1, "Abort during awaitingPairConfirmI must count 1 failed attempt")

        // 3. Transport abort AFTER PairConfirmR keeps staged pending credential and releases admission.
        //    Also test bad PairDone tag sends NO PairReject (pairing defines only 2 reply positions).
        let pair3 = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        mockListener.accept(pair3.server)
        var init3 = PairingInitiator(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: InMemoryPairingStore())
        guard case .sendFrame(let initBytes3, _) = init3.start(nowMs: clock.nowMs()),
              let initFrame3 = try? FrameCodec.decodeSingle(initBytes3)
        else {
            XCTFail("Expected PairInit")
            return
        }
        _ = await pair3.client.writeFrame(initFrame3, isFinal: false, timeoutMs: 10_000)
        guard case .success(let resp3) = await pair3.client.readFrame(timeoutMs: 10_000),
              case .sendFrame(let confirmIBytes3, _) = init3.receive(resp3, nowMs: clock.nowMs()),
              let confirmIFrame3 = try? FrameCodec.decodeSingle(confirmIBytes3)
        else {
            XCTFail("Expected PairResp and PairConfirmI")
            return
        }
        _ = await pair3.client.writeFrame(confirmIFrame3, isFinal: false, timeoutMs: 10_000)
        guard case .success(let confirmR3) = await pair3.client.readFrame(timeoutMs: 10_000) else {
            XCTFail("Expected PairConfirmR")
            return
        }
        XCTAssertEqual(confirmR3.rawType, FrameType.pairConfirmR.rawValue)

        // Send PairDone with a CORRUPTED tagKI -> responder must close silently WITHOUT sending PairReject!
        let badDone = WireFrame(type: .pairDone, body: Data(repeating: 0xEE, count: 32))
        _ = await pair3.client.writeFrame(badDone, isFinal: true, timeoutMs: 10_000)
        let afterBadDone = await pair3.client.readFrame(timeoutMs: 10_000)
        XCTAssertEqual(afterBadDone, .failure(.cancelled), "Server must close silently after bad PairDone without sending PairReject")
        XCTAssertEqual(
            pair3.server.sentFrames.map(\.frame.rawType),
            [FrameType.pairResp.rawValue, FrameType.pairConfirmR.rawValue],
            "Pairing allows only two responder reply positions (PairResp and PairConfirmR)"
        )
        // Staged pending record must still be intact in serverStore!
        let loaded = try serverStore.load()
        XCTAssertNotNil(loaded.pending, "Staged pending record must remain intact after bad/lost PairDone")

        await listener.stop()
    }

    func testAbandonedPairingExchangeDuringMakeExchangeUnregistersClosureAndReleasesConnection() async throws {
        // Subcase A: Membership changes during `makeExchange` await (authority-backed wrapped CoreServerSignalingCodec);
        // the newly created pairing exchange has waitToken == nil and MUST still be aborted so
        // `executor` unregisters its closure and releases the closed connection!
        final class PausingMakeExchangeCodec: SignalingServerCodec, AdmissionAuthorityBackedCodec, @unchecked Sendable {
            let inner: CoreServerSignalingCodec
            var admissionAuthority: any SignalingAdmissionAuthority { inner.executor }
            let onCreated: @Sendable (UUID) async -> Void

            init(inner: CoreServerSignalingCodec, onCreated: @escaping @Sendable (UUID) async -> Void) {
                self.inner = inner
                self.onCreated = onCreated
            }

            func makeExchange(
                connectionID: UUID,
                boundary: LinkBoundary,
                firstFrameType: UInt8,
                closeConnection: @escaping @Sendable () -> Void
            ) async -> (any ServerSignalingExchange)? {
                let ex = await inner.makeExchange(
                    connectionID: connectionID,
                    boundary: boundary,
                    firstFrameType: firstFrameType,
                    closeConnection: closeConnection
                )
                if ex != nil {
                    await onCreated(connectionID)
                }
                return ex
            }
        }

        // Subcase B: Production `AdmissionAuthorityBackedCodec` wrapper where `closeConnection(connID)`
        // drops liveness right after `openExchange` succeeds, before `isConnectionStillLive` runs.
        final class AuthorityBackedPausingMakeExchangeCodec: SignalingServerCodec, AdmissionAuthorityBackedCodec, @unchecked Sendable {
            let inner: CoreServerSignalingCodec
            var admissionAuthority: any SignalingAdmissionAuthority { inner.executor }
            let onCreated: @Sendable (UUID) async -> Void

            init(inner: CoreServerSignalingCodec, onCreated: @escaping @Sendable (UUID) async -> Void) {
                self.inner = inner
                self.onCreated = onCreated
            }

            func makeExchange(
                connectionID: UUID,
                boundary: LinkBoundary,
                firstFrameType: UInt8,
                closeConnection: @escaping @Sendable () -> Void
            ) async -> (any ServerSignalingExchange)? {
                let ex = await inner.makeExchange(
                    connectionID: connectionID,
                    boundary: boundary,
                    firstFrameType: firstFrameType,
                    closeConnection: closeConnection
                )
                if ex != nil {
                    await onCreated(connectionID)
                }
                return ex
            }
        }

        let clock = ContinuousSignalingClock()
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let pairInit = WireFrame(type: .pairInit, body: Data([0x01]) + Data(repeating: 0x11, count: 64))
        let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])

        // Run Subcase A: peer .20 removed via reconcile while makeExchange is awaiting!
        do {
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: InMemoryPairingStore(), clock: clock)
            let idWith20 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let idWithout20 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.30"])!
            let identityProvider = StubIdentityProvider(
                defaultResponse: .success(idWithout20),
                queuedResponses: [.success(idWith20)]
            )
            let listenerFactory = MockTransportListenerFactory()
            let createdExp = expectation(description: "makeExchange registered pairing exchange")
            let releaseBox = LockedBox<CheckedContinuation<Void, Never>?>(nil)

            let codec = PausingMakeExchangeCodec(inner: CoreServerSignalingCodec(executor: executor)) { _ in
                await withCheckedContinuation { cont in
                    releaseBox.withLock { $0 = cont }
                    createdExp.fulfill()
                }
            }
            let listener = SignalingListener(
                codec: codec,
                identityProvider: identityProvider,
                interfaceProvider: ifaceProvider,
                listenerFactory: listenerFactory,
                clock: clock
            )
            _ = await listener.reconcile(token: 1, port: 47611)
            let mockListener = listenerFactory.created.value[0]

            weak var weakConn: MockSignalingConnection?
            do {
                let conn = MockSignalingConnection(
                    remoteIPv4Hint: "100.64.0.20",
                    boundaryResult: .success(boundary),
                    incomingFrames: [.success(pairInit)]
                )
                weakConn = conn
                mockListener.accept(conn)
                await fulfillment(of: [createdExp], timeout: 10.0)
            }

            // Remove peer .20 before makeExchange returns, then release makeExchange!
            _ = await listener.reconcile(token: 2, port: 47611)
            releaseBox.withLock { cont in
                let c = cont
                cont = nil
                return c
            }?.resume()

            let deadline = ContinuousClock.now + .milliseconds(10_000)
            while ContinuousClock.now < deadline {
                let pending = await listener.pendingConnectionCount
                let reg = await executor.registeredPairingExchangeCount
                if pending == 0 && reg == 0 && weakConn == nil { break }
                try? await Task.sleep(for: .milliseconds(10))
            }

            let regPairing = await executor.registeredPairingExchangeCount
            let regOpen = await executor.registeredOpenExchangeCount
            XCTAssertEqual(regPairing, 0, "Abandoned pairing exchange closure must be unregistered from executor")
            XCTAssertEqual(regOpen, 0, "Abandoned open exchange must be unregistered from authority")
            XCTAssertNil(weakConn, "Closed connection must not be retained indefinitely by executor")
            await listener.stop()
        }

        // Run Subcase B: Production AdmissionAuthorityBackedCodec where closeConnection(connID) drops liveness
        // right after executor.openExchange registers the pairing exchange.
        do {
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: InMemoryPairingStore(), clock: clock)
            let idWith20 = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let identityProvider = StubIdentityProvider(defaultResponse: .success(idWith20))
            let listenerFactory = MockTransportListenerFactory()
            let createdExp = expectation(description: "authority-backed makeExchange registered pairing exchange")
            let createdConnID = LockedBox<UUID?>(nil)
            let releaseBox = LockedBox<CheckedContinuation<Void, Never>?>(nil)

            let codec = AuthorityBackedPausingMakeExchangeCodec(inner: CoreServerSignalingCodec(executor: executor)) { connID in
                createdConnID.withLock { $0 = connID }
                await withCheckedContinuation { cont in
                    releaseBox.withLock { $0 = cont }
                    createdExp.fulfill()
                }
            }
            let listener = SignalingListener(
                codec: codec,
                identityProvider: identityProvider,
                interfaceProvider: ifaceProvider,
                listenerFactory: listenerFactory,
                clock: clock
            )
            _ = await listener.reconcile(token: 1, port: 47611)
            let mockListener = listenerFactory.created.value[0]

            weak var weakConn: MockSignalingConnection?
            do {
                let conn = MockSignalingConnection(
                    remoteIPv4Hint: "100.64.0.20",
                    boundaryResult: .success(boundary),
                    incomingFrames: [.success(pairInit)]
                )
                weakConn = conn
                mockListener.accept(conn)
                await fulfillment(of: [createdExp], timeout: 10.0)
            }

            let connID = try XCTUnwrap(createdConnID.value)
            await listener.closeConnection(connID)
            releaseBox.withLock { cont in
                let c = cont
                cont = nil
                return c
            }?.resume()

            let deadline = ContinuousClock.now + .milliseconds(10_000)
            while ContinuousClock.now < deadline {
                let pending = await listener.pendingConnectionCount
                let reg = await executor.registeredPairingExchangeCount
                if pending == 0 && reg == 0 && weakConn == nil { break }
                try? await Task.sleep(for: .milliseconds(10))
            }

            let regPairing = await executor.registeredPairingExchangeCount
            let regOpen = await executor.registeredOpenExchangeCount
            XCTAssertEqual(regPairing, 0, "Authority-backed abandoned pairing exchange must unregister closure")
            XCTAssertEqual(regOpen, 0, "Authority-backed abandoned open exchange must unregister from authority")
            XCTAssertNil(weakConn, "Closed connection must be released when authority-backed pairing exchange is abandoned")
            await listener.stop()
        }
    }

    func testParallelConnectionsClosingWithoutSendingDoNotCountAsPairingFailureOrTakeExchangeSlot() async throws {
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let serverIP = "100.64.0.1"
        let clientIP = "100.64.0.20"
        let port: UInt16 = 47_611
        let endpoint = try PairingEndpoint(host: serverIP, port: port)

        let serverStore = InMemoryPairingStore()
        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
        let identity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: [clientIP])!
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: serverIP),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let heldTicketBox = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let answerOnOffer = LockedBox<Bool>(false)
        let offerHeldExpBox = LockedBox<XCTestExpectation?>(nil)
        let listenerBox = LockedBox<SignalingListener?>(nil)

        // Use default SignalingListenerConfiguration() (maxPendingConnectionsPerSource == 4).
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    heldTicketBox.withLock { $0 = (linkID, ticket, session) }
                    if answerOnOffer.value {
                        Task {
                            _ = await listenerBox.value?.commitAnswer(
                                linkID: linkID,
                                ticket: ticket,
                                session: session,
                                sdp: Data("v=0\r\ns=ok\r\n".utf8)
                            ) { _ in .commit }
                        }
                    } else {
                        offerHeldExpBox.value?.fulfill()
                    }
                }
            )
        )
        listenerBox.withLock { $0 = listener }
        _ = await listener.reconcile(token: 1, port: port)
        let mockListener = listenerFactory.created.value[0]

        let clientBoundary = LinkBoundary(local: clientIP, remote: serverIP, index: 12)
        let serverBoundary = LinkBoundary(local: serverIP, remote: clientIP, index: 11)

        // Test all 3 orderings of 3 connections from one source where 2 losing connections close
        // without sending anything and 1 winning connection completes full production pairing:
        //   winnerPosition 2 -> losing connections accepted 1st and 2nd (winner 3rd)
        //   winnerPosition 1 -> losing connections accepted 1st and 3rd (winner 2nd)
        //   winnerPosition 0 -> losing connections accepted 2nd and 3rd (winner 1st)
        let codes = ["1111-2222-3333", "2222-3333-4444", "3333-4444-5555"]
        var lastClientStore = InMemoryPairingStore()
        for (roundIndex, winnerPosition) in [2, 1, 0].enumerated() {
            let code = try PairingCode.parse(codes[roundIndex])
            _ = try await executor.issuePairingCode(explicitCode: code)
            let clientStore = InMemoryPairingStore()

            let loserA = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let loserB = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let winner = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)

            var ordered: [LoopbackConnectionPair] = []
            var nextLoser = 0
            let losers = [loserA, loserB]
            for pos in 0..<3 {
                if pos == winnerPosition {
                    ordered.append(winner)
                } else {
                    ordered.append(losers[nextLoser])
                    nextLoser += 1
                }
            }

            // Accept ALL 3 connections while open so losing connections precede/follow the winner!
            for pair in ordered {
                mockListener.accept(pair.server)
            }
            // Wait deterministically until all 3 are registered and waiting in readFrame (taking no exchange slot).
            let admittedAll3 = await Self.waitUntil(timeoutSeconds: 10.0) {
                await listener.pendingConnectionCount == 3
            }
            XCTAssertTrue(admittedAll3, "All 3 connections from one source must be admitted (round \(roundIndex))")
            let activeBeforeClose = await listener.pendingConnectionCount
            XCTAssertEqual(activeBeforeClose, 3, "All 3 connections from one source must be admitted (round \(roundIndex))")
            let activeExchangeBefore = await executor.activePairingExchangeID
            XCTAssertNil(activeExchangeBefore, "Silent pre-frame connections must take no pairing exchange slot")

            // Close first loser BEFORE winner sends PairInit; keep second loser open until AFTER PairInit!
            loserA.client.close()

            let client = SignalingClient(
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in winner.client },
                clock: clock
            )
            let pairTask = Task {
                await client.pair(
                    host: serverIP,
                    port: port,
                    codec: CoreClientPairingCodec(
                        localID: idI,
                        localName: "iPad-\(roundIndex)",
                        endpoint: endpoint,
                        code: code,
                        store: clientStore,
                        clock: clock
                    )
                )
            }

            // Close second loser while winner is mid-exchange (still without sending anything).
            try? await Task.sleep(for: .milliseconds(10))
            loserB.client.close()

            let pairRes = await pairTask.value
            guard case .completed = pairRes else {
                XCTFail("Winner at position \(winnerPosition) must complete pairing, got \(pairRes)")
                await listener.stop()
                return
            }

            // Wait for server-side PairDone & loser cleanup to settle.
            let settleDeadline = clock.nowMs() &+ 10_000
            while await listener.pendingConnectionCount > 0 && clock.nowMs() < settleDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }

            let sourceFailures = await executor.pairingFailureCount(forSource: clientIP)
            let totalFailures = await executor.currentPairingTotalFailures
            let activeExAfter = await executor.activePairingExchangeID
            let remainingPending = await listener.pendingConnectionCount
            XCTAssertEqual(sourceFailures, 0, "Closing without sending must NOT count as a failed pairing attempt (winnerPos=\(winnerPosition))")
            XCTAssertEqual(totalFailures, 0, "Total pairing failures must remain 0 (winnerPos=\(winnerPosition))")
            XCTAssertNil(activeExAfter, "No lingering pairing exchange slot may remain")
            XCTAssertEqual(remainingPending, 0, "All pending slots must be released cleanly")
            lastClientStore = clientStore
        }

        // Now verify the exact same 3 orderings for Session exchanges, PLUS verify a 4th connection
        // (1 existing held Offer ticket + 2 losing connections + 1 winning connection = 4) never pushes out the winner!
        let pinnedPeer = try XCTUnwrap(try lastClientStore.load().active.first)

        // Hold one Offer ticket from the same source first (occupies 1 of 4 per-source slots).
        let heldExp = expectation(description: "existing Offer ticket held")
        offerHeldExpBox.withLock { $0 = heldExp }
        answerOnOffer.withLock { $0 = false }
        let heldPair = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        let heldClient = SignalingClient(
            configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 30_000, openTimeoutMs: 30_000, negotiationTimeoutMs: 30_000),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
            ]),
            connectionFactory: MockTransportClientFactory { _, _, _ in
                mockListener.accept(heldPair.server)
                return heldPair.client
            },
            clock: clock
        )
        guard case .success(let heldChannel) = await heldClient.openSession(
            host: serverIP,
            port: port,
            codec: CoreClientSessionCodec(localID: idI, pinnedPeer: pinnedPeer, store: lastClientStore, clock: clock)
        ) else {
            XCTFail("Expected held session open")
            await listener.stop()
            return
        }
        let heldNegTask = Task {
            await heldChannel.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=held\r\n".utf8), timeoutMs: 30_000)
        }
        await fulfillment(of: [heldExp], timeout: 15.0)
        let heldTicket = try XCTUnwrap(heldTicketBox.value)

        // With 1 ticket held, test all 3 positions (winner 3rd, 2nd, 1st) with 2 losers + 1 winner (total 4 from same source!).
        answerOnOffer.withLock { $0 = true }
        for winnerPosition in [2, 1, 0] {
            let loserA = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let loserB = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
            let winner = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)

            var ordered: [LoopbackConnectionPair] = []
            var nextLoser = 0
            let losers = [loserA, loserB]
            for pos in 0..<3 {
                if pos == winnerPosition {
                    ordered.append(winner)
                } else {
                    ordered.append(losers[nextLoser])
                    nextLoser += 1
                }
            }

            for pair in ordered {
                mockListener.accept(pair.server)
            }
            let admittedAll4 = await Self.waitUntil(timeoutSeconds: 15.0) {
                await listener.pendingConnectionCount == 4
            }
            XCTAssertTrue(admittedAll4, "1 held ticket + 2 losers + 1 winner must all fit within maxPendingConnectionsPerSource=4")
            let pendingCount = await listener.pendingConnectionCount
            XCTAssertEqual(pendingCount, 4, "1 held ticket + 2 losers + 1 winner must all fit within maxPendingConnectionsPerSource=4")

            let sessionClient = SignalingClient(
                configuration: SignalingClientConfiguration(frameWaitTimeoutMs: 30_000, openTimeoutMs: 30_000, negotiationTimeoutMs: 30_000),
                interfaceProvider: StubInterfaceProvider([
                    LocalInterfaceAddress(name: "utun5", index: 12, address: clientIP),
                ]),
                connectionFactory: MockTransportClientFactory { _, _, _ in winner.client },
                clock: clock
            )
            loserA.client.close()
            guard case .success(let ch) = await sessionClient.openSession(
                host: serverIP,
                port: port,
                codec: CoreClientSessionCodec(localID: idI, pinnedPeer: pinnedPeer, store: lastClientStore, clock: clock)
            ) else {
                XCTFail("Session winner at position \(winnerPosition) must not be pushed out")
                await listener.stop()
                return
            }
            loserB.client.close()
            let negRes = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=win\r\n".utf8))
            XCTAssertEqual(negRes, .success(Data("v=0\r\ns=ok\r\n".utf8)))

            let settleDeadline = clock.nowMs() &+ 10_000
            while await listener.pendingConnectionCount > 1 && clock.nowMs() < settleDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Clean up the held ticket.
        _ = await listener.commitAnswer(
            linkID: heldTicket.linkID,
            ticket: heldTicket.ticket,
            session: heldTicket.session,
            sdp: Data("v=0\r\ns=held-done\r\n".utf8)
        ) { _ in .commit }
        let heldOutcome = await heldNegTask.value
        XCTAssertEqual(heldOutcome, .success(Data("v=0\r\ns=held-done\r\n".utf8)))

        await listener.stop()
    }

    func testCoalescedPeerMissRefreshAllowsWinningParallelConnectionWhenLoserAcceptedFirst() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.10"])!
        let refreshedID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.10", "100.64.0.25"])!

        let refreshEntered = expectation(description: "peer-miss refresh entered")
        let refreshGate = TestPauseGate()
        let identityProvider = SequencedIdentityProvider { callNumber in
            if callNumber == 1 { return initialID }
            await refreshGate.pause { refreshEntered.fulfill() }
            return refreshedID
        }

        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let offerReceived = expectation(description: "winning parallel connection admitted after coalesced refresh")

        let listener = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, _, _, _, _, boundary, _ in
                    XCTAssertEqual(boundary.remoteAddress, "100.64.0.25")
                    offerReceived.fulfill()
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let mockListener = listenerFactory.created.value[0]
        let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.25", index: 11)

        // Loser accepted FIRST triggers the peer-miss refresh; winner accepted SECOND joins the same refresh.
        let loserConn = MockSignalingConnection(remoteIPv4Hint: "100.64.0.25", boundaryResult: .success(boundary))
        let winnerConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.25",
            boundaryResult: .success(boundary),
            incomingFrames: [
                .success(makeFakeHelloFrame()),
                .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
            ]
        )

        mockListener.accept(loserConn)
        await fulfillment(of: [refreshEntered], timeout: 10.0)
        mockListener.accept(winnerConn)
        let coalescedTwo = await Self.waitUntil(timeoutSeconds: 10.0) {
            await listener.inFlightPeerRefreshSubscriberCount == 2
        }
        XCTAssertTrue(coalescedTwo, "Winner connection must join the in-flight coalesced peer-miss refresh")

        // Release the single coalesced refresh and close the loser without sending anything.
        refreshGate.release()
        loserConn.simulatePeerDisconnect(.cancelled)

        await fulfillment(of: [offerReceived], timeout: 10.0)
        let totalIdentityCalls = await identityProvider.callCount
        XCTAssertEqual(totalIdentityCalls, 2, "Parallel connections must share one coalesced peer-miss refresh")

        await listener.stop()
    }

    // MARK: - Live transport tests on macOS's real Tailscale interface

    #if os(macOS)
    func testBSDListenerDescriptorExhaustionDoesNotWedgeStopAndRecoversOrFails() async throws {
        let (testID, iface) = try await liveSelfIdentityAndInterface()

        // Subcase A: Persistent EMFILE suspends acceptance so stop() completes immediately instead of wedging.
        let emfileCalls = LockedBox<Int>(0)
        let firstEMFILEExp = expectation(description: "accept hit EMFILE")
        let listenerA = BSDTransportListener(
            localAddress: testID.selfAddress,
            interfaceName: iface.name,
            interfaceIndex: iface.index,
            port: 47_662,
            maxAcceptBatch: 8,
            exhaustionRetryDelayMs: 40,
            maxConsecutiveExhaustions: 100,
            acceptFn: { _, _, _ in
                let count = emfileCalls.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count == 1 {
                    firstEMFILEExp.fulfill()
                }
                errno = EMFILE
                return -1
            }
        )
        let startA = await listenerA.start(onNewConnection: { $0.close() }, onRuntimeFailure: { _ in })
        guard case .success = startA else {
            XCTFail("Expected listenerA start success, got \(startA)")
            return
        }
        let clientA = try Self.posixConnect(host: testID.selfAddress, port: 47_662)
        defer { Darwin.close(clientA) }
        await fulfillment(of: [firstEMFILEExp], timeout: 10.0)

        let stopClock = ContinuousClock()
        let stopStart = stopClock.now
        await listenerA.stop()
        let stopElapsed = stopStart.duration(to: stopClock.now)
        // Non-wedging stop under EMFILE: strict 500 ms locally, 5 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(
            stopElapsed,
            isSlowMachine ? .milliseconds(5_000) : .milliseconds(500),
            "stop() must execute promptly during EMFILE instead of wedging (elapsed: \(stopElapsed))"
        )

        // Subcase B: Persistent ENFILE exceeds retry bound and reports runtime failure.
        let failureReason = LockedBox<String?>(nil)
        let runtimeFailureExp = expectation(description: "persistent ENFILE reports runtime failure")
        let listenerB = BSDTransportListener(
            localAddress: testID.selfAddress,
            interfaceName: iface.name,
            interfaceIndex: iface.index,
            port: 47_663,
            maxAcceptBatch: 8,
            exhaustionRetryDelayMs: 15,
            maxConsecutiveExhaustions: 3,
            acceptFn: { _, _, _ in
                errno = ENFILE
                return -1
            }
        )
        let startB = await listenerB.start(
            onNewConnection: { $0.close() },
            onRuntimeFailure: { reason in
                failureReason.withLock { $0 = reason }
                runtimeFailureExp.fulfill()
            }
        )
        guard case .success = startB else {
            XCTFail("Expected listenerB start success, got \(startB)")
            return
        }
        let clientB = try Self.posixConnect(host: testID.selfAddress, port: 47_663)
        defer { Darwin.close(clientB) }
        await fulfillment(of: [runtimeFailureExp], timeout: 10.0)
        XCTAssertNotNil(failureReason.value)
        await listenerB.stop()

        // Subcase C: Transient EMFILE suspends and recovers after backoff to accept the real connection.
        let transientAttempts = LockedBox<Int>(0)
        let acceptedExp = expectation(description: "real connection accepted after transient EMFILE")
        let listenerC = BSDTransportListener(
            localAddress: testID.selfAddress,
            interfaceName: iface.name,
            interfaceIndex: iface.index,
            port: 47_664,
            maxAcceptBatch: 8,
            exhaustionRetryDelayMs: 25,
            maxConsecutiveExhaustions: 10,
            acceptFn: { fd, sa, len in
                let n = transientAttempts.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n <= 2 {
                    errno = EMFILE
                    return -1
                }
                return Darwin.accept(fd, sa, len)
            }
        )
        let startC = await listenerC.start(
            onNewConnection: { conn in
                conn.close()
                acceptedExp.fulfill()
            },
            onRuntimeFailure: { reason in
                XCTFail("Transient EMFILE should recover, got failure: \(reason)")
            }
        )
        guard case .success = startC else {
            XCTFail("Expected listenerC start success, got \(startC)")
            return
        }
        let clientC = try Self.posixConnect(host: testID.selfAddress, port: 47_664)
        defer { Darwin.close(clientC) }
        await fulfillment(of: [acceptedExp], timeout: 10.0)
        XCTAssertGreaterThanOrEqual(transientAttempts.value, 3)
        await listenerC.stop()

        // Subcase D: Bounded accept batch yields serial queue so stop() finishes promptly under continuous ECONNABORTED.
        let batchCalls = LockedBox<Int>(0)
        let batchStartedExp = expectation(description: "batch accept loop entered")
        let listenerD = BSDTransportListener(
            localAddress: testID.selfAddress,
            interfaceName: iface.name,
            interfaceIndex: iface.index,
            port: 47_665,
            maxAcceptBatch: 4,
            exhaustionRetryDelayMs: 20,
            maxConsecutiveExhaustions: 10,
            acceptFn: { _, _, _ in
                let n = batchCalls.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 { batchStartedExp.fulfill() }
                errno = ECONNABORTED
                return -1
            }
        )
        let startD = await listenerD.start(onNewConnection: { $0.close() }, onRuntimeFailure: { _ in })
        guard case .success = startD else {
            XCTFail("Expected listenerD start success, got \(startD)")
            return
        }
        let clientD = try Self.posixConnect(host: testID.selfAddress, port: 47_665)
        defer { Darwin.close(clientD) }
        await fulfillment(of: [batchStartedExp], timeout: 15.0)
        let batchStopStart = stopClock.now
        await listenerD.stop()
        // Non-wedging stop under continuous ECONNABORTED: strict 500 ms locally, 5 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(batchStopStart.duration(to: stopClock.now), isSlowMachine ? .milliseconds(5_000) : .milliseconds(500))
    }

    func testListenerFailsClosedWhenConfiguredInterfaceIndexDoesNotMatchKernelInterface() async throws {
        let live = try? await requireLiveTailscale()
        let testID = live?.selfAllowedIdentity ?? TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.1"])!
        let expectedUtunName = live?.interface.name ?? "utun4"
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))

        // 1. Non-existent interface index with valid utun name and Tailscale IPv4.
        let bogusIndexProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: expectedUtunName, index: 999_999, address: testID.selfAddress),
        ])
        let listenerBogus = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: bogusIndexProvider
        )
        let (bogusState, _) = await listenerBogus.reconcile(token: 1, port: 47_651)
        await listenerBogus.stop()
        if case .unavailable(let reason) = bogusState {
            XCTAssertTrue(reason.contains("IP_BOUND_IF"), "Expected IP_BOUND_IF fail-closed reason, got: \(reason)")
        } else {
            XCTFail("Listener must fail closed for non-existent interface index 999999, got \(bogusState)")
        }

        // 2. Real loopback interface index (lo0) paired with utun name and Tailscale IPv4.
        let loIndex = if_nametoindex("lo0")
        XCTAssertGreaterThan(loIndex, 0, "Expected lo0 to exist on macOS")
        let loopbackIndexProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: expectedUtunName, index: loIndex, address: testID.selfAddress),
        ])
        let listenerLoopback = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: loopbackIndexProvider
        )
        let (loopbackState, _) = await listenerLoopback.reconcile(token: 1, port: 47_652)
        await listenerLoopback.stop()
        if case .unavailable(let reason) = loopbackState {
            XCTAssertTrue(reason.contains("IP_BOUND_IF"), "Expected IP_BOUND_IF fail-closed reason for lo0, got: \(reason)")
        } else {
            XCTFail("Listener must fail closed for mismatched interface index \(loIndex) (lo0), got \(loopbackState)")
        }

        // 3. Real non-tunnel interface index (e.g. en0) paired with utun name and Tailscale IPv4.
        if let lan = SystemLocalInterfaceProvider().ipv4Interfaces().first(where: { $0.name.hasPrefix("en") && $0.index != 0 }) {
            let wrongIndexProvider = StubInterfaceProvider([
                LocalInterfaceAddress(name: expectedUtunName, index: lan.index, address: testID.selfAddress),
            ])
            let listenerWrong = SignalingListener(
                codec: FakeServerCodec(),
                identityProvider: identityProvider,
                interfaceProvider: wrongIndexProvider
            )
            let (wrongState, _) = await listenerWrong.reconcile(token: 1, port: 47_653)
            await listenerWrong.stop()
            if case .unavailable(let reason) = wrongState {
                XCTAssertTrue(reason.contains("IP_BOUND_IF"), "Expected IP_BOUND_IF fail-closed reason for \(lan.name), got: \(reason)")
            } else {
                XCTFail("Listener must fail closed for mismatched interface index \(lan.index) (\(lan.name)), got \(wrongState)")
            }
        }
    }

    func testUnboundAcceptedSocketFailsClosedWithoutAddressFallback() async throws {
        let (testID, iface) = try await liveSelfIdentityAndInterface()
        let port: UInt16 = 47_653

        // Open a plain listening socket WITHOUT IP_BOUND_IF (bound interface index == 0).
        let srv = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        XCTAssertGreaterThanOrEqual(srv, 0)
        defer { close(srv) }
        var one: Int32 = 1
        setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        inet_pton(AF_INET, testID.selfAddress, &sin.sin_addr)
        let bindRC = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(srv, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(srv, 4), 0)

        let clientFD = try Self.posixConnect(host: testID.selfAddress, port: port)
        defer { Darwin.close(clientFD) }

        var peer = sockaddr_storage()
        var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let acceptedFD = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(srv, $0, &peerLen)
            }
        }
        XCTAssertGreaterThanOrEqual(acceptedFD, 0)

        // Wrap unbound acceptedFD (IP_BOUND_IF == 0) in BSDFramedConnection.
        // Even though localAddress belongs to utun4 in SystemLocalInterfaceProvider,
        // startAndResolveBoundary MUST fail closed with .boundaryViolation (never fall back).
        let conn = BSDFramedConnection(
            acceptedFD: acceptedFD,
            expectedLocalAddress: testID.selfAddress,
            expectedInterfaceName: iface.name,
            expectedInterfaceIndex: iface.index,
            remoteIPv4Hint: testID.selfAddress
        )
        let result = await conn.startAndResolveBoundary(
            timeoutMs: 10_000,
            interfaceProvider: SystemLocalInterfaceProvider()
        )
        XCTAssertEqual(result, .failure(.boundaryViolation))
        XCTAssertTrue(conn.isClosedSnapshot)
    }

    private final class ObservingBSDSignalingConnection: SignalingConnection, @unchecked Sendable {
        private struct State {
            var observedBeforeTicketTransfer: SignalFailure?
            var watchEventHandler: (@Sendable (SignalFailure) -> Void)?
        }

        private let inner: any SignalingConnection
        private let state: LockedBox<State>

        var connectionID: UUID { inner.connectionID }
        var remoteIPv4Hint: String? { inner.remoteIPv4Hint }
        var isClosedSnapshot: Bool { inner.isClosedSnapshot }

        /// Non-nil iff the receiver positively observed EOF (`.cancelled`) or an unsolicited trailing
        /// byte (`.malformed`) via `startDisconnectWatch` or `checkLiveBeforeTicketTransfer` before
        /// ticket transfer.
        var observedBeforeTicketTransfer: SignalFailure? {
            state.value.observedBeforeTicketTransfer
        }

        init(inner: any SignalingConnection, onWatchEvent: (@Sendable (SignalFailure) -> Void)?) {
            self.inner = inner
            self.state = LockedBox(State(watchEventHandler: onWatchEvent))
        }

        func startAndResolveBoundary(
            timeoutMs: UInt64,
            interfaceProvider: any LocalInterfaceProvider
        ) async -> Result<LinkBoundary, SignalFailure> {
            await inner.startAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
        }

        func connectAndResolveBoundary(
            timeoutMs: UInt64,
            interfaceProvider: any LocalInterfaceProvider
        ) async -> SignalingConnectResult {
            await inner.connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
        }

        func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
            await inner.readFrame(timeoutMs: timeoutMs)
        }

        func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
            await inner.writeFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs)
        }

        func enqueueWriteFrame(
            _ frame: WireFrame,
            isFinal: Bool,
            timeoutMs: UInt64,
            completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
        ) {
            inner.enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs, completion: completion)
        }

        func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
            let immediate = await inner.startDisconnectWatch { [weak self] reason in
                onEvent(reason)
                let cb = self?.state.withLock { s -> (@Sendable (SignalFailure) -> Void)? in
                    let h = s.watchEventHandler
                    s.watchEventHandler = nil
                    return h
                }
                cb?(reason)
            }
            if let immediate {
                let cb = state.withLock { s -> (@Sendable (SignalFailure) -> Void)? in
                    if s.observedBeforeTicketTransfer == nil {
                        s.observedBeforeTicketTransfer = immediate
                    }
                    let h = s.watchEventHandler
                    s.watchEventHandler = nil
                    return h
                }
                cb?(immediate)
            }
            return immediate
        }

        func checkLiveBeforeTicketTransfer() -> SignalFailure? {
            let result = inner.checkLiveBeforeTicketTransfer()
            if let result {
                state.withLock { s in
                    if s.observedBeforeTicketTransfer == nil {
                        s.observedBeforeTicketTransfer = result
                    }
                }
            }
            return result
        }

        func stopDisconnectWatch() {
            inner.stopDisconnectWatch()
        }

        func close() {
            inner.close()
        }

        func closeAndWaitForDescriptorClosed() async {
            await inner.closeAndWaitForDescriptorClosed()
        }
    }

    private final class ObservingBSDTransportListener: SignalingTransportListener, @unchecked Sendable {
        private let inner: any SignalingTransportListener
        private let onAccept: @Sendable (any SignalingConnection) -> any SignalingConnection

        init(
            inner: any SignalingTransportListener,
            onAccept: @escaping @Sendable (any SignalingConnection) -> any SignalingConnection
        ) {
            self.inner = inner
            self.onAccept = onAccept
        }

        func start(
            onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
            onRuntimeFailure: @escaping @Sendable (String) -> Void
        ) async -> Result<Void, SignalingBindError> {
            let wrap = self.onAccept
            return await inner.start(
                onNewConnection: { conn in
                    onNewConnection(wrap(conn))
                },
                onRuntimeFailure: onRuntimeFailure
            )
        }

        func stop() async {
            await inner.stop()
        }
    }

    private final class ObservingBSDTransportListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
        private let inner = BSDTransportListenerFactory()
        private let latestConnBox = LockedBox<ObservingBSDSignalingConnection?>(nil)
        private let nextWatchEventHandlerBox = LockedBox<(@Sendable (SignalFailure) -> Void)?>(nil)

        var latestConnection: ObservingBSDSignalingConnection? { latestConnBox.value }

        func setNextWatchEventHandler(_ handler: (@Sendable (SignalFailure) -> Void)?) {
            nextWatchEventHandlerBox.withLock { $0 = handler }
        }

        func resetLatestConnection() {
            latestConnBox.withLock { $0 = nil }
        }

        func makeListener(
            localAddress: String,
            interfaceName: String,
            interfaceIndex: UInt32,
            port: UInt16
        ) throws -> any SignalingTransportListener {
            let base = try inner.makeListener(
                localAddress: localAddress,
                interfaceName: interfaceName,
                interfaceIndex: interfaceIndex,
                port: port
            )
            return ObservingBSDTransportListener(inner: base) { [weak self] rawConn in
                let watchHandler = self?.nextWatchEventHandlerBox.withLock { h -> (@Sendable (SignalFailure) -> Void)? in
                    let cur = h
                    h = nil
                    return cur
                }
                let wrapped = ObservingBSDSignalingConnection(inner: rawConn, onWatchEvent: watchHandler)
                self?.latestConnBox.withLock { $0 = wrapped }
                return wrapped
            }
        }
    }

    private static func waitUntilListenerDrained(_ listener: SignalingListener, timeoutMs: Int64 = 10_000) async {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            let conns = await listener.pendingConnectionCount
            let tix = await listener.pendingTicketCount
            if conns == 0 && tix == 0 { return }
            await Task.yield()
        }
    }

    func testRealTCPHalfCloseDuringOfferAuthenticationPreventsOfferDispatch() async throws {
        let (testID, _) = try await liveSelfIdentityAndInterface()
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))
        let codec = FakeServerCodec()
        let authEntered = expectation(description: "Offer authentication entered")
        let receiverObservedEOF = expectation(description: "Receiver observed EOF on real BSD socket")
        let observedReason = LockedBox<SignalFailure?>(nil)
        let authGate = TestPauseGate()
        codec.offerAuthHook.withLock {
            $0 = {
                await authGate.pause { authEntered.fulfill() }
            }
        }

        let observingFactory = ObservingBSDTransportListenerFactory()
        observingFactory.setNextWatchEventHandler { reason in
            observedReason.withLock { $0 = reason }
            receiverObservedEOF.fulfill()
        }

        let offerDispatched = LockedBox<Bool>(false)
        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            listenerFactory: observingFactory,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, _, _, _, _, _, _ in
                    offerDispatched.withLock { $0 = true }
                }
            )
        )
        let port: UInt16 = 47_655
        _ = await listener.reconcile(token: 1, port: port)

        let fd = try Self.posixConnect(host: testID.selfAddress, port: port)
        defer { Darwin.close(fd) }
        try Self.sendAll(fd: fd, data: try FrameCodec.encode(makeFakeHelloFrame()))
        let challenge = try Self.readWireFrame(fd: fd)
        XCTAssertEqual(challenge.rawType, FrameType.challenge.rawValue)
        try Self.sendAll(fd: fd, data: try FrameCodec.encode(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))))

        // Wait until the server is suspended inside Offer authentication.
        await fulfillment(of: [authEntered], timeout: 10.0)

        // Perform a REAL graceful TCP half-close (FIN) and gate release on receiver-side EOF observation (no sleeps).
        XCTAssertEqual(Darwin.shutdown(fd, SHUT_WR), 0)
        await fulfillment(of: [receiverObservedEOF], timeout: 10.0)
        XCTAssertEqual(observedReason.value, .cancelled, "Receiver watch must observe EOF (.cancelled)")

        // Release Offer authentication -> server MUST detect the observed FIN and NOT dispatch onOffer.
        authGate.release()

        // Server must close the connection (EOF == 0, not timeout) and finish draining cleanly.
        _ = Self.assertPeerClosed(fd: fd, maxElapsedMs: 1_000, allowReset: false)
        await Self.waitUntilListenerDrained(listener)

        XCTAssertFalse(offerDispatched.value, "Real TCP FIN observed on receiver during Offer auth must prevent onOffer dispatch")
        XCTAssertEqual(codec.abortedReasons.value.last, .cancelled)
        let tickets = await listener.pendingTicketCount
        XCTAssertEqual(tickets, 0)

        await listener.stop()
    }

    func testRealNetworkPendingFINOrUnsolicitedByteBeforeOfferAuthWithZeroDelayNeverDispatchesOffer() async throws {
        enum OfferLifecycleEvent: Equatable, Sendable {
            case offer(linkID: UUID, ticket: UUID)
            case cancelled(linkID: UUID, ticket: UUID)
        }

        func assertUnsynchronizedOutcome(
            events: [OfferLifecycleEvent],
            label: String
        ) {
            if events.isEmpty {
                return
            }
            guard events.count == 2,
                  case .offer(let oLink, let oTicket) = events[0],
                  case .cancelled(let cLink, let cTicket) = events[1]
            else {
                XCTFail("\(label): unsynchronized FIN/trailing-byte must yield either 0 events or [offer, matching cancel], got \(events)")
                return
            }
            XCTAssertEqual(oLink, cLink, "\(label): cancellation linkID must match Offer linkID")
            XCTAssertEqual(oTicket, cTicket, "\(label): cancellation ticket must match Offer ticket")
        }

        let (testID, _) = try await liveSelfIdentityAndInterface()
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))

        // Part 1: FakeServerCodec with ZERO authentication delay.
        // For both trailing-byte (even) and shutdown(SHUT_WR) (odd) iterations:
        // - Strict zero-dispatch is asserted whenever the receiver positively observed EOF or the
        //   trailing byte before ticket transfer.
        // - Otherwise (kernel had not yet delivered the FIN or trailing byte before ticket transfer),
        //   either 0 events or [offer, matching cancel] is permitted, with 0 surviving tickets.
        do {
            let codec = FakeServerCodec()
            let observingFactory = ObservingBSDTransportListenerFactory()
            let iterEvents = LockedBox<[OfferLifecycleEvent]>([])
            let listener = SignalingListener(
                codec: codec,
                identityProvider: identityProvider,
                listenerFactory: observingFactory,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, _, _, _ in
                        iterEvents.withLock { $0.append(.offer(linkID: linkID, ticket: ticket)) }
                    },
                    onTicketCancelled: { linkID, ticket in
                        iterEvents.withLock { $0.append(.cancelled(linkID: linkID, ticket: ticket)) }
                    }
                )
            )
            let livePort: UInt16 = 47_658
            _ = await listener.reconcile(token: 1, port: livePort)
            defer { Task { await listener.stop() } }

            for iteration in 0..<16 {
                iterEvents.withLock { $0.removeAll() }
                observingFactory.resetLatestConnection()
                let fd = try Self.posixConnect(host: testID.selfAddress, port: livePort)
                defer { Darwin.close(fd) }
                try Self.sendAll(fd: fd, data: try FrameCodec.encode(makeFakeHelloFrame()))
                let challenge = try Self.readWireFrame(fd: fd)
                XCTAssertEqual(challenge.rawType, FrameType.challenge.rawValue)

                let offerWire = try FrameCodec.encode(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8)))
                if iteration % 2 == 0 {
                    try Self.sendAll(fd: fd, data: offerWire + Data([0xFF]))
                } else {
                    try Self.sendAll(fd: fd, data: offerWire)
                    XCTAssertEqual(Darwin.shutdown(fd, SHUT_WR), 0)
                }
                _ = Self.assertPeerClosed(fd: fd, maxElapsedMs: 1_500, allowReset: true)
                await Self.waitUntilListenerDrained(listener)

                if let observed = observingFactory.latestConnection?.observedBeforeTicketTransfer {
                    XCTAssertTrue(
                        iterEvents.value.isEmpty,
                        "FakeServerCodec iter \(iteration): receiver observed \(observed) before ticket transfer so dispatch must be STRICT 0, got \(iterEvents.value)"
                    )
                } else {
                    assertUnsynchronizedOutcome(events: iterEvents.value, label: "FakeServerCodec iter \(iteration)")
                }
                let tickets = await listener.pendingTicketCount
                XCTAssertEqual(tickets, 0, "No surviving ticket may remain after FIN/trailing byte")
            }

            await listener.stop()
        }

        // Part 2: Production CoreServerSignalingCodec + CoreCredentialExecutor with ZERO auth delay.
        // Same receiver-side gating: strict 0 dispatch when receiver observed EOF/trailing byte before
        // ticket transfer, otherwise 0 or [offer, matching cancel] with 0 surviving tickets.
        do {
            let clock = ContinuousSignalingClock()
            let idI = DeviceID(bytes: Array(0x40...0x4F))!
            let idR = DeviceID(bytes: Array(0x50...0x5F))!
            let rev = UUID()
            let key = Data(repeating: 0x77, count: 32)
            let serverRec = PeerRecord(id: idI, revision: rev, name: "iPad", key: key, endpoint: nil)!
            let clientRec = PeerRecord(id: idR, revision: rev, name: "Mac", key: key, endpoint: "\(testID.selfAddress):47660")!
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let observingFactory = ObservingBSDTransportListenerFactory()

            let iterEvents = LockedBox<[OfferLifecycleEvent]>([])
            let listener = SignalingListener(
                executor: executor,
                identityProvider: identityProvider,
                listenerFactory: observingFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, _, _, _ in
                        iterEvents.withLock { $0.append(.offer(linkID: linkID, ticket: ticket)) }
                    },
                    onTicketCancelled: { linkID, ticket in
                        iterEvents.withLock { $0.append(.cancelled(linkID: linkID, ticket: ticket)) }
                    }
                )
            )
            let livePort: UInt16 = 47_660
            _ = await listener.reconcile(token: 1, port: livePort)
            defer { Task { await listener.stop() } }

            for iteration in 0..<12 {
                iterEvents.withLock { $0.removeAll() }
                observingFactory.resetLatestConnection()
                let fd = try Self.posixConnect(host: testID.selfAddress, port: livePort)
                defer { Darwin.close(fd) }

                var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRec)
                guard case .sendHello(let helloBytes, _) = try initiator.start(nowMs: clock.nowMs()) else {
                    XCTFail("Expected Hello")
                    return
                }
                try Self.sendAll(fd: fd, data: helloBytes)
                let challenge = try Self.readWireFrame(fd: fd)
                guard case .readyForOffer = initiator.receiveChallenge(challenge, nowMs: clock.nowMs()),
                      case .sendOffer(let offerBytes, _) = initiator.buildOffer(
                          session: UUID(),
                          sdp: Data("v=0\r\ns=zero-delay\r\n".utf8),
                          nowMs: clock.nowMs()
                      )
                else {
                    XCTFail("Expected Offer")
                    return
                }

                if iteration % 2 == 0 {
                    try Self.sendAll(fd: fd, data: offerBytes + Data([0xFF]))
                } else {
                    try Self.sendAll(fd: fd, data: offerBytes)
                    XCTAssertEqual(Darwin.shutdown(fd, SHUT_WR), 0)
                }
                _ = Self.assertPeerClosed(fd: fd, maxElapsedMs: 1_500, allowReset: true)
                await Self.waitUntilListenerDrained(listener)

                if let observed = observingFactory.latestConnection?.observedBeforeTicketTransfer {
                    XCTAssertTrue(
                        iterEvents.value.isEmpty,
                        "Production Core iter \(iteration): receiver observed \(observed) before ticket transfer so dispatch must be STRICT 0, got \(iterEvents.value)"
                    )
                } else {
                    assertUnsynchronizedOutcome(events: iterEvents.value, label: "Production Core iter \(iteration)")
                }
                let tickets = await listener.pendingTicketCount
                XCTAssertEqual(tickets, 0, "No surviving ticket may remain after FIN/trailing byte")
            }

            await listener.stop()
        }

        // Part 3: Production CoreServerSignalingCodec on real BSD sockets gated strictly on
        // receiver-side observation (ZERO sleeps) of (a) EOF via `shutdown(SHUT_WR)` and
        // (b) an unsolicited trailing byte `0xFF` before `acceptOffer` runs -> STRICT ZERO dispatch!
        do {
            final class PausingAcceptOfferCoreCodec: AdmissionAuthorityBackedCodec, @unchecked Sendable {
                let inner: CoreServerSignalingCodec
                let onBeforeAcceptOffer: @Sendable () async -> Void
                var admissionAuthority: any SignalingAdmissionAuthority { inner.admissionAuthority }

                init(inner: CoreServerSignalingCodec, onBeforeAcceptOffer: @escaping @Sendable () async -> Void) {
                    self.inner = inner
                    self.onBeforeAcceptOffer = onBeforeAcceptOffer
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
                    return ExchangeWrapper(inner: ex, onBeforeAcceptOffer: onBeforeAcceptOffer)
                }

                final class ExchangeWrapper: AuthorityOfferAcceptingExchange, @unchecked Sendable {
                    let inner: any ServerSignalingExchange
                    let onBeforeAcceptOffer: @Sendable () async -> Void

                    init(inner: any ServerSignalingExchange, onBeforeAcceptOffer: @escaping @Sendable () async -> Void) {
                        self.inner = inner
                        self.onBeforeAcceptOffer = onBeforeAcceptOffer
                    }

                    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
                        await inner.handleFrame(frame, waitToken: waitToken)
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
                        await onBeforeAcceptOffer()
                        guard let auth = inner as? (any AuthorityOfferAcceptingExchange) else { return .close }
                        return await auth.acceptOfferOnAuthority(
                            frame: frame,
                            waitToken: waitToken,
                            connection: connection,
                            boundary: boundary,
                            expectedTarget: expectedTarget,
                            listenerGeneration: listenerGeneration,
                            watchState: watchState,
                            newID: newID
                        )
                    }

                    func encodeReply(_ reply: Reply) async -> EncodedServerReply { await inner.encodeReply(reply) }
                    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async { await inner.handleWaitTimeout(waitToken: waitToken, deadlineMs: deadlineMs) }
                    func abort(waitToken: UInt64?, reason: SignalFailure) async { await inner.abort(waitToken: waitToken, reason: reason) }
                }
            }

            let clock = ContinuousSignalingClock()
            let idI = DeviceID(bytes: Array(0x40...0x4F))!
            let idR = DeviceID(bytes: Array(0x50...0x5F))!
            let rev = UUID()
            let key = Data(repeating: 0x78, count: 32)
            let livePort: UInt16 = 47_666
            let serverRec = PeerRecord(id: idI, revision: rev, name: "iPad", key: key, endpoint: nil)!
            let clientRec = PeerRecord(id: idR, revision: rev, name: "Mac", key: key, endpoint: "\(testID.selfAddress):\(livePort)")!
            let serverStore = InMemoryPairingStore(active: [serverRec])
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)
            let observingFactory = ObservingBSDTransportListenerFactory()

            let beforeAcceptExpBox = LockedBox<XCTestExpectation?>(nil)
            let releaseBeforeAccept = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            let events = LockedBox<[OfferLifecycleEvent]>([])
            let codec = PausingAcceptOfferCoreCodec(inner: CoreServerSignalingCodec(executor: executor)) {
                await withCheckedContinuation { cont in
                    releaseBeforeAccept.withLock { $0 = cont }
                    beforeAcceptExpBox.value?.fulfill()
                }
            }
            let listener = SignalingListener(
                codec: codec,
                identityProvider: identityProvider,
                listenerFactory: observingFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, _, _, _ in
                        events.withLock { $0.append(.offer(linkID: linkID, ticket: ticket)) }
                    },
                    onTicketCancelled: { linkID, ticket in
                        events.withLock { $0.append(.cancelled(linkID: linkID, ticket: ticket)) }
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: livePort)
            defer { Task { await listener.stop() } }

            // Subcase 3a: Real TCP FIN observed on receiver side before `acceptOffer` runs (no sleeps).
            // Subcase 3b: Real trailing byte 0xFF observed on receiver side before `acceptOffer` runs (no sleeps).
            for sendTrailingByte in [false, true] {
                let label = sendTrailingByte ? "trailing-byte" : "FIN"
                events.withLock { $0.removeAll() }
                let beforeAcceptEntered = expectation(description: "Paused before acceptOffer (\(label))")
                beforeAcceptExpBox.withLock { $0 = beforeAcceptEntered }
                let receiverObserved = expectation(description: "Receiver observed \(label) on real BSD socket")
                let observedReason = LockedBox<SignalFailure?>(nil)
                observingFactory.setNextWatchEventHandler { reason in
                    observedReason.withLock { $0 = reason }
                    receiverObserved.fulfill()
                }

                let fd = try Self.posixConnect(host: testID.selfAddress, port: livePort)
                defer { Darwin.close(fd) }
                var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRec)
                guard case .sendHello(let helloBytes, _) = try initiator.start(nowMs: clock.nowMs()) else {
                    XCTFail("Expected Hello (\(label))")
                    return
                }
                try Self.sendAll(fd: fd, data: helloBytes)
                let challenge = try Self.readWireFrame(fd: fd)
                guard case .readyForOffer = initiator.receiveChallenge(challenge, nowMs: clock.nowMs()),
                      case .sendOffer(let offerBytes, _) = initiator.buildOffer(
                          session: UUID(),
                          sdp: Data("v=0\r\ns=\(label)-before-probe\r\n".utf8),
                          nowMs: clock.nowMs()
                      )
                else {
                    XCTFail("Expected Offer (\(label))")
                    return
                }
                try Self.sendAll(fd: fd, data: offerBytes)
                await fulfillment(of: [beforeAcceptEntered], timeout: 10.0)

                // Trigger real FIN or trailing byte and wait on RECEIVER-SIDE observation (NO sleeps!).
                if sendTrailingByte {
                    try Self.sendAll(fd: fd, data: Data([0xFF]))
                } else {
                    XCTAssertEqual(Darwin.shutdown(fd, SHUT_WR), 0)
                }
                await fulfillment(of: [receiverObserved], timeout: 10.0)
                XCTAssertEqual(
                    observedReason.value,
                    sendTrailingByte ? .malformed : .cancelled,
                    "Receiver watch must observe \(sendTrailingByte ? ".malformed" : ".cancelled") for \(label)"
                )

                releaseBeforeAccept.withLock { c in let r = c; c = nil; return r }?.resume()

                _ = Self.assertPeerClosed(fd: fd, maxElapsedMs: 1_500, allowReset: sendTrailingByte)
                await Self.waitUntilListenerDrained(listener)
                XCTAssertTrue(
                    events.value.isEmpty,
                    "Receiver-observed \(label) before acceptOffer must yield STRICT 0 dispatch, got \(events.value)"
                )
                let tickets = await listener.pendingTicketCount
                XCTAssertEqual(tickets, 0)
            }

            await listener.stop()
        }
    }

    func testDisconnectWatchInstallationIsAwaitedBeforeOfferAuthAndFinalSocketCheckGuardsTicketTransfer() async throws {
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)

        // Subcase A: Watch installation takes 30 ms and discovers a pending FIN; Offer authentication
        // has ZERO delay, yet must NEVER run or dispatch onOffer because watch installation is awaited.
        do {
            let listenerFactory = MockTransportListenerFactory()
            let codec = FakeServerCodec()
            let authCalled = LockedBox<Bool>(false)
            codec.offerAuthHook.withLock {
                $0 = { authCalled.withLock { $0 = true } }
            }
            let offerDispatched = LockedBox<Bool>(false)
            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: ifaceProvider,
                listenerFactory: listenerFactory,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { _, _, _, _, _, _, _ in
                        offerDispatched.withLock { $0 = true }
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: 47611)
            let mockListener = listenerFactory.created.value[0]

            let conn = MockSignalingConnection(
                remoteIPv4Hint: "100.64.0.20",
                boundaryResult: .success(boundary),
                incomingFrames: [
                    .success(makeFakeHelloFrame()),
                    .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
                ]
            )
            conn.configureWatchTestBehavior(startDelayMs: 30, startImmediateFailure: .cancelled)
            mockListener.accept(conn)

            let deadline = ContinuousClock.now + .milliseconds(10_000)
            while ContinuousClock.now < deadline {
                let pending = await listener.pendingConnectionCount
                if conn.isClosedSnapshot && pending == 0 { break }
                try? await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertFalse(authCalled.value, "Offer auth must not begin when awaited startDisconnectWatch detects pending FIN")
            XCTAssertFalse(offerDispatched.value)
            XCTAssertEqual(codec.abortedReasons.value.last, .cancelled)
            XCTAssertTrue(conn.isClosedSnapshot)
            let ticketsA = await listener.pendingTicketCount
            XCTAssertEqual(ticketsA, 0)
            await listener.stop()
        }

        // Subcase B: Initial watch probe is clean, Offer authenticates, then serialized final socket
        // check (`checkLiveBeforeTicketTransfer`) sees FIN before transferring ownership to ticket!
        do {
            let listenerFactory = MockTransportListenerFactory()
            let codec = FakeServerCodec()
            let conn = MockSignalingConnection(
                remoteIPv4Hint: "100.64.0.20",
                boundaryResult: .success(boundary),
                incomingFrames: [
                    .success(makeFakeHelloFrame()),
                    .success(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))),
                ]
            )
            codec.offerAuthHook.withLock {
                $0 = {
                    // FIN arrives in kernel socket during Offer authentication before watch callback runs.
                    conn.configureWatchTestBehavior(finalTicketCheckFailure: .cancelled)
                }
            }
            let offerDispatched = LockedBox<Bool>(false)
            let listener = SignalingListener(
                codec: codec,
                identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
                interfaceProvider: ifaceProvider,
                listenerFactory: listenerFactory,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { _, _, _, _, _, _, _ in
                        offerDispatched.withLock { $0 = true }
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: 47611)
            let mockListener = listenerFactory.created.value[0]
            mockListener.accept(conn)

            let deadline = ContinuousClock.now + .milliseconds(10_000)
            while ContinuousClock.now < deadline {
                let pending = await listener.pendingConnectionCount
                if conn.isClosedSnapshot && pending == 0 { break }
                try? await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertFalse(offerDispatched.value, "Final socket check before ticket transfer must suppress onOffer")
            XCTAssertEqual(codec.abortedReasons.value.last, .cancelled)
            XCTAssertTrue(conn.isClosedSnapshot)
            let ticketsB = await listener.pendingTicketCount
            XCTAssertEqual(ticketsB, 0)
            await listener.stop()
        }
    }

    func testSocketClosureHelperRejectsOpenSocketTimeout() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            Darwin.close(fds[0])
            Darwin.close(fds[1])
        }
        var tv = timeval(tv_sec: 0, tv_usec: 120_000)
        XCTAssertEqual(setsockopt(fds[0], SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)), 0)

        // Peer fds[1] remains OPEN -> recv hits EAGAIN/EWOULDBLOCK -> MUST be rejected as NOT closed!
        let outcome = Self.checkPeerClosed(fd: fds[0], maxElapsedMs: 1_000, allowReset: true)
        if case .closed = outcome {
            XCTFail("checkPeerClosed must reject a receive timeout on an open socket")
        }

        // Now close fds[1] -> clean EOF -> accepted!
        Darwin.close(fds[1])
        fds[1] = -1
        let closedOutcome = Self.checkPeerClosed(fd: fds[0], maxElapsedMs: isSlowMachine ? 10_000 : 1_000, allowReset: false)
        if case .failed(let msg) = closedOutcome {
            XCTFail("Expected clean EOF after peer close, got: \(msg)")
        }
    }

    private func liveSelfIdentityAndInterface() async throws -> (TailscaleIdentity, LocalInterfaceAddress) {
        let live = try await requireLiveTailscale()
        return (live.selfAllowedIdentity, live.interface)
    }

    func testRealNetworkSessionExchangeMaxSDPAndBindingIsolation() async throws {
        let (testID, iface) = try await liveSelfIdentityAndInterface()
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))
        let codec = FakeServerCodec()
        let port: UInt16 = 47_641

        let expectedOfferSDP = Data(("v=0\r\no=- 1 1 IN IP4 \(testID.selfAddress)\r\n" + String(repeating: "a", count: 1024)).utf8)
        let expectedAnswerSDP = Data(repeating: 0x41, count: Timing.maxSDPBytes) // Exact max 65,485 bytes!

        let repliedExp = expectation(description: "server replied")
        let capturedBoundary = LockedBox<LinkBoundary?>(nil)
        let listenerBox = LockedBox<SignalingListener?>(nil)

        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, boundary, sdp in
                    capturedBoundary.withLock { $0 = boundary }
                    XCTAssertEqual(sdp, expectedOfferSDP)
                    Task {
                        if let l = listenerBox.value {
                            _ = await l.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: expectedAnswerSDP) { _ in .commit }
                        }
                    }
                },
                onReplied: { _, _, result in
                    if case .failure(let err) = result {
                        XCTFail("Expected reply success, got \(err)")
                    }
                    repliedExp.fulfill()
                }
            )
        )
        listenerBox.withLock { $0 = listener }

        let (state, invalid) = await listener.reconcile(token: 1, port: port)
        XCTAssertEqual(state, .listening(address: testID.selfAddress, index: iface.index, port: port))
        XCTAssertTrue(invalid.isEmpty)

        // 1. Verify loopback (127.0.0.1) and LAN (en0) are strictly refused (ECONNREFUSED).
        XCTAssertEqual(Self.posixConnectErrno(host: "127.0.0.1", port: port), ECONNREFUSED)
        if let lan = SystemLocalInterfaceProvider().ipv4Interfaces().first(where: { $0.name.hasPrefix("en") && $0.isUpAndRunning }) {
            XCTAssertEqual(Self.posixConnectErrno(host: lan.address, port: port), ECONNREFUSED)
        }

        // 2. Run full 2-phase Session exchange over real NWConnection <-> NWListener on Tailscale IPv4.
        let client = SignalingClient()
        let sessionCodec = FakeClientSessionCodec()
        let openResult = await client.openSession(host: testID.selfAddress, port: port, codec: sessionCodec)
        guard case .success(let channel) = openResult else {
            XCTFail("Expected openSession to succeed, got \(openResult)")
            await listener.stop()
            return
        }
        XCTAssertEqual(channel.boundary.localAddress, testID.selfAddress)
        XCTAssertEqual(channel.boundary.remoteAddress, testID.selfAddress)
        XCTAssertEqual(channel.boundary.localInterfaceIndex, iface.index)

        let negotiateResult = await channel.negotiate(session: UUID(), offerSDP: expectedOfferSDP)
        XCTAssertEqual(negotiateResult, .success(expectedAnswerSDP))

        await fulfillment(of: [repliedExp], timeout: 10.0)
        XCTAssertEqual(capturedBoundary.value, channel.boundary)

        await listener.stop()
    }

    func testRealNetworkPairingExchangeAndRejection() async throws {
        let (testID, iface) = try await liveSelfIdentityAndInterface()
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))
        let codec = FakeServerCodec()
        let port: UInt16 = 47_642

        let listener = SignalingListener(codec: codec, identityProvider: identityProvider)
        let (state, _) = await listener.reconcile(token: 1, port: port)
        XCTAssertEqual(state, .listening(address: testID.selfAddress, index: iface.index, port: port))

        let client = SignalingClient()
        let fakePairingCodec = FakeClientPairingCodec()
        let pairRes = await client.pair(host: testID.selfAddress, port: port, codec: fakePairingCodec)
        XCTAssertEqual(
            pairRes,
            .completed(
                revision: fakePairingCodec.committedRevision,
                boundary: LinkBoundary(local: testID.selfAddress, remote: testID.selfAddress, index: iface.index)
            )
        )

        // Wait deterministically for server to finish reading final PairDone frame.
        let pairingCompleted = await Self.waitUntil(timeoutSeconds: 10.0) { codec.completedPairings.value == 1 }
        XCTAssertTrue(pairingCompleted)
        XCTAssertEqual(codec.completedPairings.value, 1)

        // Now test PairReject(reason: 2 expired) at ConfirmI.
        codec.pairingBehavior.withLock { $0 = .rejectAtConfirm(2) }
        let rejected = await client.pair(host: testID.selfAddress, port: port, codec: FakeClientPairingCodec())
        XCTAssertEqual(rejected, .failed(.rejected(.expiredOrNoCode)))

        await listener.stop()
    }

    func testRealNetworkPortConflictIdentityLossAndRebind() async throws {
        let (testID, iface) = try await liveSelfIdentityAndInterface()
        let idProvider1 = StubIdentityProvider(defaultResponse: .success(testID))
        let idProvider2 = StubIdentityProvider(defaultResponse: .success(testID))
        let portA: UInt16 = 47_643
        let portB: UInt16 = 47_644

        let listener1 = SignalingListener(codec: FakeServerCodec(), identityProvider: idProvider1)
        let listener2 = SignalingListener(codec: FakeServerCodec(), identityProvider: idProvider2)

        let (s1, _) = await listener1.reconcile(token: 1, port: portA)
        XCTAssertEqual(s1, .listening(address: testID.selfAddress, index: iface.index, port: portA))

        // Second listener binding same Tailscale IP:port must report .portInUse(portA)
        // and leave valid media boundaries untouched (invalidLinks == []).
        let validLink = UUID()
        let validBoundary = LinkBoundary(local: testID.selfAddress, remote: testID.selfAddress, index: iface.index)
        let (conflictState, conflictInvalid) = await listener2.reconcile(
            token: 1,
            port: portA,
            activeLinkBoundaries: [validLink: validBoundary]
        )
        XCTAssertEqual(conflictState, .portInUse(portA))
        XCTAssertTrue(conflictInvalid.isEmpty, "Socket conflict alone must leave valid media links alone")

        // Simulate Tailscale identity loss on listener1 (without touching tailscaled!).
        await idProvider1.setDefault(.failure(TailscaleIdentityError.notRunning("Stopped")))
        let (lostState, lostInvalid) = await listener1.reconcile(
            token: 2,
            port: portA,
            activeLinkBoundaries: [validLink: validBoundary]
        )
        if case .unavailable = lostState {
            // Expected fail-closed state.
        } else {
            XCTFail("Expected .unavailable on identity loss, got \(lostState)")
        }
        XCTAssertEqual(lostInvalid, Set([validLink]))
        XCTAssertEqual(Self.posixConnectErrno(host: testID.selfAddress, port: portA), ECONNREFUSED)

        // Restore identity and rebind to portB.
        await idProvider1.setDefault(.success(testID))
        let (reboundState, _) = await listener1.reconcile(token: 3, port: portB)
        XCTAssertEqual(reboundState, .listening(address: testID.selfAddress, index: iface.index, port: portB))
        XCTAssertEqual(Self.posixConnectErrno(host: testID.selfAddress, port: portA), ECONNREFUSED)

        let client = SignalingClient()
        let openOnB = await client.openSession(host: testID.selfAddress, port: portB, codec: FakeClientSessionCodec())
        if case .success(let ch) = openOnB {
            await ch.close()
        } else {
            XCTFail("Expected client connect on rebound portB to succeed, got \(openOnB)")
        }

        await listener1.stop()
        await listener2.stop()
    }

    func testRealNetworkTicketCancellationOnClientDisconnectAndUnsolicitedBytes() async throws {
        let (testID, _) = try await liveSelfIdentityAndInterface()
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))
        let codec = FakeServerCodec()
        let port: UInt16 = 47_645

        let offer1Exp = expectation(description: "offer1 received")
        let cancel1Exp = expectation(description: "ticket1 cancelled on client FIN")
        let heldTicket = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)

        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    heldTicket.withLock { $0 = (linkID, ticket, session) }
                    offer1Exp.fulfill()
                },
                onTicketCancelled: { _, ticket in
                    if ticket == heldTicket.value?.ticket {
                        cancel1Exp.fulfill()
                    }
                }
            )
        )
        _ = await listener.reconcile(token: 1, port: port)

        // Open a raw POSIX client, perform Hello -> Challenge -> Offer, then close TCP while ticket is held.
        let fd = try Self.posixConnect(host: testID.selfAddress, port: port)
        try Self.sendAll(fd: fd, data: try FrameCodec.encode(makeFakeHelloFrame()))
        let challengeData = try Self.readWireFrame(fd: fd)
        XCTAssertEqual(challengeData.rawType, FrameType.challenge.rawValue)
        try Self.sendAll(fd: fd, data: try FrameCodec.encode(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))))

        await fulfillment(of: [offer1Exp], timeout: 10.0)
        close(fd) // Client cancels by closing TCP!

        await fulfillment(of: [cancel1Exp], timeout: 10.0)
        let held = try XCTUnwrap(heldTicket.value)
        // Replying after client cancellation must fail cleanly without hanging.
        let lateReply = await listener.commitAnswer(linkID: held.linkID, ticket: held.ticket, session: held.session, sdp: Data("v=0\r\n".utf8)) { _ in .commit }
        if case .failure(let err) = lateReply {
            XCTAssertEqual(err, .cancelled)
        } else {
            XCTFail("Expected .failure(.cancelled) for reply after client cancellation")
        }

        // Now test Receiver-initiated cancelTicket(ticket).
        let offer2Exp = expectation(description: "offer2 received")
        let heldTicket2 = LockedBox<UUID?>(nil)
        let unexpectedCancel = LockedBox<Bool>(false)
        let listener2 = SignalingListener(
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, t, _, _, _, _, _ in
                    heldTicket2.withLock { $0 = t }
                    offer2Exp.fulfill()
                },
                onTicketCancelled: { _, _ in
                    unexpectedCancel.withLock { $0 = true }
                }
            )
        )
        let port2: UInt16 = 47_646
        _ = await listener2.reconcile(token: 1, port: port2)

        let fd2 = try Self.posixConnect(host: testID.selfAddress, port: port2)
        defer { close(fd2) }
        try Self.sendAll(fd: fd2, data: try FrameCodec.encode(makeFakeHelloFrame()))
        _ = try Self.readWireFrame(fd: fd2)
        try Self.sendAll(fd: fd2, data: try FrameCodec.encode(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))))
        await fulfillment(of: [offer2Exp], timeout: 10.0)

        let ticket2 = try XCTUnwrap(heldTicket2.value)
        await listener2.cancelTicket(ticket2)

        // Peer must observe EOF promptly and onTicketCancelled must NOT fire for Receiver-initiated cancel.
        _ = Self.assertPeerClosed(fd: fd2, maxElapsedMs: 1_000, allowReset: true)
        XCTAssertFalse(unexpectedCancel.value)

        // Now test unsolicited trailing byte sent by client while ticket is held -> cancels ticket as .malformed!
        let offer3Exp = expectation(description: "offer3 received")
        let cancel3Exp = expectation(description: "ticket3 cancelled on unsolicited byte")
        let heldTicket3 = LockedBox<UUID?>(nil)
        let codec3 = FakeServerCodec()
        let listener3 = SignalingListener(
            codec: codec3,
            identityProvider: identityProvider,
            callbacks: SignalingListenerCallbacks(
                onOffer: { _, t, _, _, _, _, _ in
                    heldTicket3.withLock { $0 = t }
                    offer3Exp.fulfill()
                },
                onTicketCancelled: { _, t in
                    if t == heldTicket3.value {
                        cancel3Exp.fulfill()
                    }
                }
            )
        )
        let port3: UInt16 = 47_648
        _ = await listener3.reconcile(token: 1, port: port3)

        let fd3 = try Self.posixConnect(host: testID.selfAddress, port: port3)
        defer { close(fd3) }
        try Self.sendAll(fd: fd3, data: try FrameCodec.encode(makeFakeHelloFrame()))
        _ = try Self.readWireFrame(fd: fd3)
        try Self.sendAll(fd: fd3, data: try FrameCodec.encode(makeFakeOfferFrame(session: UUID(), sdp: Data("v=0\r\n".utf8))))
        await fulfillment(of: [offer3Exp], timeout: 10.0)

        // Send an illegal trailing byte after Offer while server holds the ticket.
        try Self.sendAll(fd: fd3, data: Data([0xFF]))
        await fulfillment(of: [cancel3Exp], timeout: 10.0)
        XCTAssertEqual(codec3.abortedReasons.value.last, .malformed)
        _ = Self.assertPeerClosed(fd: fd3, maxElapsedMs: 1_000, allowReset: true)

        await listener.stop()
        await listener2.stop()
        await listener3.stop()
    }

    func testRealNetworkAllRejectRepliesBadTagAndNegotiateTimeout() async throws {
        let (testID, _) = try await liveSelfIdentityAndInterface()
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))
        let codec = FakeServerCodec()
        let port: UInt16 = 47_649

        let nextReply = LockedBox<NonAnswerReply?>(.busy)
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let ticketCancelledExp = expectation(description: "ticket cancelled when client negotiation times out")
        let expectCancel = LockedBox<Bool>(false)

        let listener = SignalingListener(
            codec: codec,
            identityProvider: identityProvider,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    guard let reply = nextReply.value else { return } // nil = stall for timeout test
                    Task {
                        if let l = listenerBox.value {
                            _ = await l.reject(linkID: linkID, ticket: ticket, session: session, reply: reply)
                        }
                    }
                },
                onTicketCancelled: { _, _ in
                    if expectCancel.value {
                        ticketCancelledExp.fulfill()
                    }
                }
            )
        )
        listenerBox.withLock { $0 = listener }
        _ = await listener.reconcile(token: 1, port: port)

        let client = SignalingClient()

        // Signed Reject & RejectPlain reply variants
        let cases: [(NonAnswerReply, SignalFailure)] = [
            (.busy, .busy),
            (.noCandidate, .noCandidate),
            (.internalError, .internalError),
            (.notRecognised, .notRecognised),
            (.close, .cancelled),
        ]
        for (serverReply, expectedFailure) in cases {
            nextReply.withLock { $0 = serverReply }
            let openRes = await client.openSession(host: testID.selfAddress, port: port, codec: FakeClientSessionCodec())
            guard case .success(let ch) = openRes else {
                XCTFail("Expected openSession success for \(serverReply)")
                continue
            }
            let negRes = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8))
            XCTAssertEqual(negRes, .failure(expectedFailure), "Mismatch for server reply \(serverReply)")
        }

        // Bad Offer tag -> server closes silently.
        let openBadTag = await client.openSession(
            host: testID.selfAddress,
            port: port,
            codec: FakeClientSessionCodec(offerTagByte: 0x00)
        )
        if case .success(let ch) = openBadTag {
            let negBad = await ch.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8))
            XCTAssertEqual(negBad, .failure(.cancelled))
        } else {
            XCTFail("Expected openSession success before bad-tag Offer")
        }

        // RejectPlain at Hello (1 = notRecognised, 2 = plainVersion, 4 = plainBusy).
        for (code, expected): (UInt8, SignalFailure) in [(1, .notRecognised), (2, .plainVersion), (4, .plainBusy)] {
            codec.helloBehavior.withLock { $0 = .rejectPlain(code) }
            let res = await client.openSession(host: testID.selfAddress, port: port, codec: FakeClientSessionCodec())
            if case .failure(let err) = res {
                XCTAssertEqual(err, expected)
            } else {
                XCTFail("Expected \(expected) for RejectPlain(\(code))")
            }
        }
        codec.helloBehavior.withLock { $0 = .challenge }

        // Client negotiate deadline (250 ms) beats 5 s frame wait when server stalls, AND cancels held ticket!
        nextReply.withLock { $0 = nil }
        expectCancel.withLock { $0 = true }
        let openStall = await client.openSession(host: testID.selfAddress, port: port, codec: FakeClientSessionCodec())
        guard case .success(let chStall) = openStall else {
            XCTFail("Expected openSession success for stall test")
            await listener.stop()
            return
        }
        let clock = ContinuousClock()
        let start = clock.now
        let stallRes = await chStall.negotiate(session: UUID(), offerSDP: Data("v=0\r\n".utf8), timeoutMs: 250)
        let elapsed = start.duration(to: clock.now)
        XCTAssertEqual(stallRes, .failure(.timeout))
        // Negotiate 250 ms deadline beats 5 s frame wait: strict 1.5 s locally, widened to 5 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(elapsed, isSlowMachine ? .milliseconds(5_000) : .milliseconds(1_500))
        await fulfillment(of: [ticketCancelledExp], timeout: 15.0)

        await listener.stop()
    }

    func testRealNetworkUnknownPeerRejected() async throws {
        let live = try await requireLiveTailscale()
        let liveID = live.identity
        // Exclude selfAddress from peerAddresses -> same-host connect from selfAddress is NOT a known peer!
        let strictPeers = liveID.peerAddresses.subtracting([liveID.selfAddress])
        let strictID = TailscaleIdentity(selfAddress: liveID.selfAddress, peerAddresses: strictPeers)!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(strictID))
        let port: UInt16 = 47_650

        let listener = SignalingListener(codec: FakeServerCodec(), identityProvider: identityProvider)
        _ = await listener.reconcile(token: 1, port: port)

        let fd = try Self.posixConnect(host: liveID.selfAddress, port: port)
        defer { close(fd) }
        try? Self.sendAll(fd: fd, data: try FrameCodec.encode(makeFakeHelloFrame()))
        _ = Self.assertPeerClosed(fd: fd, maxElapsedMs: 1_500, allowReset: true)
        let calls = await identityProvider.callCount
        XCTAssertGreaterThanOrEqual(calls, 2, "Must refresh Tailscale peer list once on miss")

        await listener.stop()
    }

    func testRealNetworkOversizedAndSlowPartialFrameTimeout() async throws {
        let (testID, _) = try await liveSelfIdentityAndInterface()
        let identityProvider = StubIdentityProvider(defaultResponse: .success(testID))
        let port: UInt16 = 47_647

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 400),
            codec: FakeServerCodec(),
            identityProvider: identityProvider
        )
        _ = await listener.reconcile(token: 1, port: port)

        // 1. Oversized frame length (65537 = 0x00010001) -> server closes immediately with EOF/RST.
        let fdOver = try Self.posixConnect(host: testID.selfAddress, port: port)
        try Self.sendAll(fd: fdOver, data: Data([0x00, 0x01, 0x00, 0x01]))
        _ = Self.assertPeerClosed(fd: fdOver, maxElapsedMs: 1_000, allowReset: true)
        close(fdOver)

        // 2. Zero-length frame (0x00000000) -> server closes immediately with EOF/RST.
        let fdZero = try Self.posixConnect(host: testID.selfAddress, port: port)
        try Self.sendAll(fd: fdZero, data: Data([0x00, 0x00, 0x00, 0x00]))
        _ = Self.assertPeerClosed(fd: fdZero, maxElapsedMs: 1_000, allowReset: true)
        close(fdZero)

        // 3. Slow/partial frame with separated chunks sent across the 400 ms frame deadline:
        //    send header at t=0, chunk 1 at t=120 ms, chunk 2 at t=240 ms, chunk 3 at t=340 ms.
        //    A timer restarted on every read would not fire until >= 740 ms; a fixed 400 ms frame
        //    deadline MUST close with EOF/RST before 620 ms.
        let fdSlow = try Self.posixConnect(host: testID.selfAddress, port: port)
        let clock = ContinuousClock()
        let start = clock.now
        try Self.sendAll(fd: fdSlow, data: Data([0x00, 0x00, 0x00, 0x64])) // length = 100
        try? await Task.sleep(for: .milliseconds(120))
        try? Self.sendAll(fd: fdSlow, data: Data([0x10])) // type = Hello (allow EPIPE if server deadline fired during runner pause)
        try? await Task.sleep(for: .milliseconds(120))
        try? Self.sendAll(fd: fdSlow, data: Data(repeating: 0x01, count: 5))
        try? await Task.sleep(for: .milliseconds(100))
        try? Self.sendAll(fd: fdSlow, data: Data(repeating: 0x02, count: 5))

        _ = Self.assertPeerClosed(fd: fdSlow, maxElapsedMs: isSlowMachine ? 5_000 : 500, allowReset: true)
        let totalElapsed = start.duration(to: clock.now)
        close(fdSlow)

        XCTAssertGreaterThanOrEqual(totalElapsed, .milliseconds(340))
        // Fixed 400 ms server frame deadline: strict < 640 ms locally, widened under SKYMIC_SLOW_MACHINE=1 for scheduling pauses.
        XCTAssertLessThan(
            totalElapsed,
            isSlowMachine ? .milliseconds(5_000) : .milliseconds(640),
            "Frame deadline must NOT be extended by separated partial reads (elapsed: \(totalElapsed))"
        )

        // Confirm quota slot released.
        let quotaReleased = await Self.waitUntil(timeoutSeconds: 10.0) { await listener.pendingConnectionCount == 0 }
        XCTAssertTrue(quotaReleased)
        let remaining = await listener.pendingConnectionCount
        XCTAssertEqual(remaining, 0)

        await listener.stop()
    }

    func testRealNetworkParallelConnectionsClosingWithoutSendingAcceptedFirstSecondThird() async throws {
        let (testID, iface) = try await liveSelfIdentityAndInterface()
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let port: UInt16 = 47_657
        let endpoint = try PairingEndpoint(host: testID.selfAddress, port: port)

        let serverStore = InMemoryPairingStore()
        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac-Race", store: serverStore, clock: clock)
        let listener = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor),
            identityProvider: StubIdentityProvider(defaultResponse: .success(testID)),
            clock: clock
        )
        let (state, _) = await listener.reconcile(token: 1, port: port)
        XCTAssertEqual(state, .listening(address: testID.selfAddress, index: iface.index, port: port))

        let codes = ["1234-5678-9ABC", "2345-6789-ABCD", "3456-789A-BCDE"]
        // winnerPos 2 -> losers accepted 1st & 2nd; winnerPos 1 -> losers 1st & 3rd; winnerPos 0 -> losers 2nd & 3rd.
        for (idx, winnerPos) in [2, 1, 0].enumerated() {
            let code = try PairingCode.parse(codes[idx])
            _ = try await executor.issuePairingCode(explicitCode: code)

            var fds: [Int32] = []
            for _ in 0..<3 {
                fds.append(try Self.posixConnect(host: testID.selfAddress, port: port))
            }
            defer {
                for fd in fds where fd >= 0 {
                    Darwin.close(fd)
                }
            }
            let allAccepted = await Self.waitUntil(timeoutSeconds: 10.0) {
                await listener.pendingConnectionCount == 3
            }
            XCTAssertTrue(allAccepted, "All 3 parallel TCP connections must be admitted before closing losers")

            // Close the two losing sockets WITHOUT sending a single byte.
            for i in 0..<3 where i != winnerPos {
                Darwin.close(fds[i])
                fds[i] = -1
            }

            // Complete full real Core PairingInitiator exchange on the winning socket.
            let winFD = fds[winnerPos]
            let clientStore = InMemoryPairingStore()
            var initiator = PairingInitiator(
                localID: idI,
                localName: "iPad-Live-\(idx)",
                endpoint: endpoint,
                code: code,
                store: clientStore
            )
            guard case .sendFrame(let initBytes, _) = initiator.start(nowMs: clock.nowMs()) else {
                XCTFail("Expected PairInit")
                await listener.stop()
                return
            }
            try Self.sendAll(fd: winFD, data: initBytes)
            let respFrame = try Self.readWireFrame(fd: winFD)
            guard case .sendFrame(let confirmIBytes, _) = initiator.receive(respFrame, nowMs: clock.nowMs()) else {
                XCTFail("Expected PairConfirmI for winnerPos=\(winnerPos)")
                await listener.stop()
                return
            }
            try Self.sendAll(fd: winFD, data: confirmIBytes)
            let confirmRFrame = try Self.readWireFrame(fd: winFD)
            guard case .completed(_, let doneBytes) = initiator.receive(confirmRFrame, nowMs: clock.nowMs()) else {
                XCTFail("Expected PairDone for winnerPos=\(winnerPos)")
                await listener.stop()
                return
            }
            try Self.sendAll(fd: winFD, data: doneBytes)
            _ = Self.assertPeerClosed(fd: winFD, maxElapsedMs: 1_500, allowReset: true)
            Darwin.close(winFD)
            fds[winnerPos] = -1

            let settleDeadline = clock.nowMs() &+ 10_000
            while await listener.pendingConnectionCount > 0 && clock.nowMs() < settleDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }

            let sourceFailures = await executor.pairingFailureCount(forSource: testID.selfAddress)
            let totalFailures = await executor.currentPairingTotalFailures
            let pendingAfter = await listener.pendingConnectionCount
            XCTAssertEqual(sourceFailures, 0, "Live losing connections must not count as pairing failures (winnerPos=\(winnerPos))")
            XCTAssertEqual(totalFailures, 0)
            XCTAssertEqual(pendingAfter, 0)
        }

        await listener.stop()
    }

    /// Opt-in live cross-node harness driven by `MICLINK_CROSS_NODE_PORT` (no-op in normal `swift test`).
    /// Uses real `TailscaleCLIIdentityProvider`, `SystemLocalInterfaceProvider`, and `BSDTransportListenerFactory`
    /// with default wire-protocol limits (8 total, 4 per source, 5 s frame wait).
    func testCrossNodeLiveListenerHarness() async throws {
        guard let portStr = ProcessInfo.processInfo.environment["MICLINK_CROSS_NODE_PORT"],
              let port = UInt16(portStr),
              port >= Timing.minPort
        else {
            throw XCTSkip("Set MICLINK_CROSS_NODE_PORT to run the live cross-node listener harness")
        }
        _ = try await requireLiveTailscale()

        let logPath = ProcessInfo.processInfo.environment["MICLINK_CROSS_NODE_LOG"]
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

        let codec = FakeServerCodec()
        let doneExp = expectation(description: "cross-node harness quit requested")
        let listenerBox = LockedBox<SignalingListener?>(nil)
        let fulfilled = LockedBox<Bool>(false)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            codec: codec,
            identityProvider: TailscaleCLIIdentityProvider(),
            interfaceProvider: SystemLocalInterfaceProvider(),
            listenerFactory: BSDTransportListenerFactory(),
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, boundary, sdp in
                    let prefix = String(data: sdp.prefix(4), encoding: .utf8) ?? ""
                    let mode: String
                    if prefix == "HOLD" {
                        mode = "hold"
                    } else if prefix == "MAX:" {
                        mode = "max"
                    } else if prefix == "QUIT" {
                        mode = "quit"
                    } else {
                        mode = "normal"
                    }
                    writeLog("OFFER local=\(boundary.localAddress) remote=\(boundary.remoteAddress) index=\(boundary.localInterfaceIndex) sdpBytes=\(sdp.count) mode=\(mode)")

                    guard mode != "hold" else { return }
                    Task {
                        guard let l = listenerBox.value else { return }
                        let replySDP: Data
                        if mode == "max" {
                            replySDP = Data(repeating: 0x42, count: Timing.maxSDPBytes)
                        } else if mode == "quit" {
                            replySDP = Data("v=0\r\ns=bye\r\n".utf8)
                        } else {
                            replySDP = Data("v=0\r\ns=answer-ok\r\n".utf8)
                        }
                        let res = await l.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: replySDP) { _ in .commit }
                        if case .success = res {
                            writeLog("REPLIED ok mode=\(mode)")
                        } else {
                            writeLog("REPLIED failed mode=\(mode)")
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
                },
                onTicketCancelled: { _, ticket in
                    writeLog("CANCELLED ticket=\(ticket.uuidString)")
                }
            )
        )
        listenerBox.withLock { $0 = listener }

        let (state, _) = await listener.reconcile(token: 1, port: port)
        guard case .listening(let address, let index, let boundPort) = state else {
            writeLog("FAILED state=\(state)")
            XCTFail("Failed to bind live cross-node listener: \(state)")
            return
        }
        writeLog("READY address=\(address) index=\(index) port=\(boundPort)")

        await fulfillment(of: [doneExp], timeout: 60.0)
        writeLog("PAIRING_COMPLETED count=\(codec.completedPairings.value)")
        await listener.stop()
        writeLog("STOPPED")
    }

    // MARK: - POSIX test socket helpers

    private enum PeerCloseCheck {
        case closed(Duration)
        case failed(String)
    }

    private static func checkPeerClosed(
        fd: Int32,
        maxElapsedMs: Int64,
        allowReset: Bool
    ) -> PeerCloseCheck {
        let clock = ContinuousClock()
        let start = clock.now
        var byte: UInt8 = 0
        while true {
            let n = Darwin.recv(fd, &byte, 1, 0)
            let elapsed = start.duration(to: clock.now)
            if n > 0 {
                return .failed("Expected peer closure (EOF/RST), but received unexpected byte 0x\(String(byte, radix: 16))")
            }
            if n == 0 {
                if elapsed > .milliseconds(maxElapsedMs) {
                    return .failed("Peer closed with EOF after \(elapsed), exceeding bound of \(maxElapsedMs) ms")
                }
                return .closed(elapsed)
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT {
                return .failed("Receive timed out (errno=\(err)) after \(elapsed) — peer left connection open")
            }
            if allowReset && (err == ECONNRESET || err == EPIPE || err == ECONNABORTED) {
                if elapsed > .milliseconds(maxElapsedMs) {
                    return .failed("Peer reset connection after \(elapsed), exceeding bound of \(maxElapsedMs) ms")
                }
                return .closed(elapsed)
            }
            return .failed("Unexpected recv error errno=\(err) after \(elapsed)")
        }
    }

    @discardableResult
    private static func assertPeerClosed(
        fd: Int32,
        maxElapsedMs: Int64 = 1_500,
        allowReset: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Duration {
        // Keep strict TCP EOF/RST latency bounds locally; widen under SKYMIC_SLOW_MACHINE=1 for runner thread pauses.
        let effectiveMaxMs = isSlowMachine ? max(maxElapsedMs, 10_000) : maxElapsedMs
        switch checkPeerClosed(fd: fd, maxElapsedMs: effectiveMaxMs, allowReset: allowReset) {
        case .closed(let elapsed):
            return elapsed
        case .failed(let message):
            XCTFail(message, file: file, line: line)
            return .zero
        }
    }

    private static func posixConnectErrno(host: String, port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0 ? 0 : errno
    }

    private static func posixConnect(host: String, port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e))
        }
        return fd
    }

    private static func sendAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                guard n > 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                sent += n
            }
        }
    }

    private static func readExact(fd: Int32, count: Int) throws -> Data {
        var buf = Data(count: count)
        var offset = 0
        try buf.withUnsafeMutableBytes { raw in
            while offset < count {
                let n = recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
                guard n > 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(n == 0 ? EPIPE : errno))
                }
                offset += n
            }
        }
        return buf
    }

    private static func readWireFrame(fd: Int32) throws -> WireFrame {
        let header = try readExact(fd: fd, count: 4)
        let len = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        let payload = try readExact(fd: fd, count: len)
        return WireFrame(rawType: payload[0], body: Data(payload.dropFirst()))
    }
    #endif

    func testSupersededReconcileTokenRejectedBeforeGenerationChangeOrTeardown() async throws {
        let id = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(id))
        let interfaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        let codec = FakeServerCodec()
        let stateEvents = LockedBox<[(UInt64, ListenerState)]>([])

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            codec: codec,
            identityProvider: identityProvider,
            interfaceProvider: interfaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, _ in
                    stateEvents.withLock { $0.append((token, state)) }
                }
            )
        )

        // Newer wake command (token 5) enters first and starts listening.
        let (wakeState, _) = await listener.reconcile(token: 5, port: 47611)
        XCTAssertEqual(wakeState, .listening(address: "100.64.0.1", index: 11, port: 47611))
        XCTAssertEqual(listenerFactory.created.value.count, 1)
        let activeTransport = listenerFactory.created.value[0]
        XCTAssertFalse(activeTransport.isStopped)

        // Older sleep stop command (token 4) and duplicate token (token 5) arrive out of order:
        // must be rejected BEFORE mutating reconcileGeneration, tearing down, or calling onStateChange.
        let (staleStopState, staleStopInvalid) = await listener.reconcile(token: 4, port: nil)
        XCTAssertEqual(staleStopState, .listening(address: "100.64.0.1", index: 11, port: 47611))
        XCTAssertTrue(staleStopInvalid.isEmpty)
        XCTAssertFalse(activeTransport.isStopped)

        let (dupStopState, dupStopInvalid) = await listener.reconcile(token: 5, port: nil)
        XCTAssertEqual(dupStopState, .listening(address: "100.64.0.1", index: 11, port: 47611))
        XCTAssertTrue(dupStopInvalid.isEmpty)
        XCTAssertFalse(activeTransport.isStopped)

        XCTAssertEqual(stateEvents.value.count, 1)
        XCTAssertEqual(stateEvents.value[0].0, 5)

        // Genuine newer stop (token 6) succeeds and tears down cleanly.
        let (stopState, _) = await listener.reconcile(token: 6, port: nil)
        XCTAssertEqual(stopState, .stopped)
        XCTAssertTrue(activeTransport.isStopped)
        XCTAssertEqual(stateEvents.value.count, 2)
        XCTAssertEqual(stateEvents.value[1].0, 6)
    }

    /// Regression for unbounded peer-miss refresh wait: if `identityProvider.currentIdentity()` stalls
    /// past `frameWaitTimeoutMs`, `SignalingListener.checkPeerAllowed` must end the wait within its
    /// own deadline, close the connection, release the slot, notify `onListenerFailed`, AND separately
    /// cancel and terminate the underlying provider work without relying on teardown release.
    func testStalledPeerMissRefreshEndsOnFrameWaitDeadlineWithoutProviderReturning() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let refreshEntered = expectation(description: "peer-miss refresh entered")
        let providerCancelled = expectation(description: "provider work cancelled on frameWaitTimeoutMs")
        let providerExited = expectation(description: "provider underlying work exited on cancellation")
        let fallbackGate = TestPauseGate()
        let listenerFailedExp = expectation(description: "onListenerFailed fired on stalled peer refresh timeout")

        defer {
            fallbackGate.release()
        }

        let identityProvider = SequencedIdentityProvider { callNumber in
            if callNumber == 1 {
                return initialID
            }
            defer { providerExited.fulfill() }
            try await Self.cancellablePause(
                fallbackGate: fallbackGate,
                onEntered: { refreshEntered.fulfill() },
                onCancel: { providerCancelled.fulfill() }
            )
            return initialID
        }
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()
        // Use SleepSimulatingClock so the 150 ms deadline cannot fire before the spawned provider Task reaches refreshEntered.
        let clock = SleepSimulatingClock(startMs: 1_000)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 150),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onListenerFailed: { _ in
                    listenerFailedExp.fulfill()
                }
            )
        )

        let (state, _) = await listener.reconcile(token: 1, port: 47611)
        XCTAssertEqual(state, .listening(address: "100.64.0.1", index: 11, port: 47611))

        let missConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.99",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        listenerFactory.created.value[0].accept(missConn)
        await fulfillment(of: [refreshEntered], timeout: 15.0)
        // Advance virtual clock deterministically once provider is parked inside refreshEntered.
        clock.advance(byMs: 150)

        // 1. Verify listener deadline enforcement and slot cleanup.
        await fulfillment(of: [listenerFailedExp], timeout: 15.0)

        let deadline = ContinuousClock.now + .seconds(10)
        var cleanedUp = false
        while ContinuousClock.now < deadline {
            let pending = await listener.pendingConnectionCount
            if missConn.isClosedSnapshot && pending == 0 {
                cleanedUp = true
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(cleanedUp, "Stalled peer-miss refresh must close connection and release slot within frameWaitTimeoutMs")

        // 2. Separately verify provider cancellation and termination BEFORE teardown fallbackGate release.
        await fulfillment(of: [providerCancelled, providerExited], timeout: 10.0)
        await listener.stop()
    }

    /// Regression for uncancelled `inFlightPeerRefresh.task`: stopping the listener while a peer-miss
    /// refresh is in flight must cancel the shared refresh task immediately (not wait for a 5s timeout).
    func testStalledPeerMissRefreshCancelsSharedTaskImmediatelyOnListenerStop() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let refreshEntered = expectation(description: "peer-miss refresh entered")
        let refreshCancelled = expectation(description: "in-flight peer-miss refresh task cancelled on stop")
        let providerGate = TestPauseGate()

        defer {
            providerGate.release()
        }

        let identityProvider = SequencedIdentityProvider { callNumber in
            if callNumber == 1 {
                return initialID
            }
            return await withTaskCancellationHandler {
                await providerGate.pause { refreshEntered.fulfill() }
                return initialID
            } onCancel: {
                refreshCancelled.fulfill()
            }
        }
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 5_000),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let missConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.99",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        listenerFactory.created.value[0].accept(missConn)
        await fulfillment(of: [refreshEntered], timeout: 10.0)

        await listener.stop()

        // Must cancel the refresh task immediately — well under the 5 s frame wait timeout.
        await fulfillment(of: [refreshCancelled], timeout: 10.0)
        XCTAssertTrue(missConn.isClosedSnapshot)
        let pending = await listener.pendingConnectionCount
        XCTAssertEqual(pending, 0)
    }

    /// Regression for uncancellable `EnqueuedWriteWaiter.wait()` inside `finishReplyCommitOutcome`:
    /// cancelling the task awaiting `commitAnswer` must close the connection and end the wait
    /// immediately rather than hanging indefinitely when the underlying write is still pending.
    func testCommitAnswerWriteWaitEndsImmediatelyOnCallerTaskCancellation() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(initialID))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let offerExp = expectation(description: "offer received")
        let offerMeta = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 5_000),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    offerMeta.withLock { $0 = (linkID, ticket, session) }
                    offerExp.fulfill()
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let pair = LoopbackConnectionPair(
            clientBoundary: LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12),
            serverBoundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11),
            holdServerFinalWrite: true
        )
        defer {
            pair.client.close()
            pair.server.close()
        }

        listenerFactory.created.value[0].accept(pair.server)
        _ = await pair.client.writeFrame(makeFakeHelloFrame(), isFinal: false, timeoutMs: 10_000)
        _ = await pair.client.readFrame(timeoutMs: 10_000)
        let session = UUID()
        _ = await pair.client.writeFrame(
            makeFakeOfferFrame(session: session, sdp: Data("v=0\r\ns=cancel-write\r\n".utf8)),
            isFinal: false,
            timeoutMs: 10_000
        )
        await fulfillment(of: [offerExp], timeout: 10.0)
        guard let meta = offerMeta.value else {
            XCTFail("Missing offer metadata")
            return
        }

        let commitDone = expectation(description: "commitAnswer returned after task cancellation")
        let commitOutcome = LockedBox<Result<Void, SignalFailure>?>(nil)
        let commitTask = Task {
            let res = await listener.commitAnswer(
                linkID: meta.linkID,
                ticket: meta.ticket,
                session: meta.session,
                sdp: Data("v=0\r\ns=ans\r\n".utf8)
            ) { _ in .commit }
            commitOutcome.withLock { $0 = res }
            commitDone.fulfill()
        }
        defer {
            commitTask.cancel()
            pair.client.close()
            pair.server.close()
        }

        let queued = await pair.server.waitUntilFinalWriteQueued(timeoutMs: 10_000)
        guard queued else {
            XCTFail("Timed out waiting for final Answer write to be enqueued")
            commitTask.cancel()
            await listener.stop()
            return
        }
        commitTask.cancel()

        // Must resolve promptly via caller cancellation WITHOUT closing the already-committed transport write.
        await fulfillment(of: [commitDone], timeout: 10.0)
        if case .failure(.cancelled) = commitOutcome.value {
            // expected
        } else {
            XCTFail("Expected .failure(.cancelled) on cancelled commitAnswer write wait, got \(String(describing: commitOutcome.value))")
        }
        XCTAssertFalse(pair.server.isClosedSnapshot, "Committed final reply must remain owned by the authority after caller cancellation")
        XCTAssertTrue(pair.server.releaseHeldFinalWrite())
        let delivered = await pair.client.readFrame(timeoutMs: 10_000)
        if case .success = delivered {
            // expected intact delivery
        } else {
            XCTFail("Expected intact Answer frame delivered after caller cancellation, got \(delivered)")
        }
        XCTAssertTrue(pair.server.isClosedSnapshot)
        await listener.stop()
    }

    /// regression: mirrors `ReceiverEffectRunner.commitAnswerSynchronously` disposing the link
    /// (and cancelling its own Answer task synchronously inside the `commit` callback) when `ReceiverMachine`
    /// emits `.reply(.busy)` and `.link(.close)` together. The enqueued signed `Reject(.busy)` frame MUST
    /// survive caller cancellation, complete on the transport, be received intact by the client, and fire
    /// `onReplied` exactly once with `.failure(.busy)`.
    func testRejectedAnswerDisposingReceiverInsideCommitCallbackDeliversHeldRejectOnce() async {
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let key = Data(repeating: 0x3A, count: 32)
        let revision = UUID()
        let serverRecord = PeerRecord(id: idI, revision: revision, name: "iPad", key: key, endpoint: nil)!
        let clientRecord = PeerRecord(id: idR, revision: revision, name: "Mac", key: key, endpoint: "100.64.0.1:47611")!
        let serverStore = InMemoryPairingStore(active: [serverRecord])
        let clock = VirtualSignalingClock()
        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let identityProvider = StubIdentityProvider(defaultResponse: .success(initialID))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
        ])
        let listenerFactory = MockTransportListenerFactory()

        let offerExp = expectation(description: "offer received")
        let offerMeta = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
        let repliedExp = expectation(description: "onReplied fired after held write delivered")
        repliedExp.assertForOverFulfill = true
        let repliedEvents = LockedBox<[(UUID, UUID, Result<Void, SignalFailure>)]>([])

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 2_000),
            executor: executor,
            identityProvider: identityProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    offerMeta.withLock { $0 = (linkID, ticket, session) }
                    offerExp.fulfill()
                },
                onReplied: { linkID, ticket, result in
                    repliedEvents.withLock { $0.append((linkID, ticket, result)) }
                    repliedExp.fulfill()
                }
            )
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let pair = LoopbackConnectionPair(
            clientBoundary: LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12),
            serverBoundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11),
            holdServerFinalWrite: true,
            clock: clock
        )
        let answerTaskBox = LockedBox<Task<Result<Void, SignalFailure>, Never>?>(nil)
        defer {
            answerTaskBox.value?.cancel()
            pair.client.close()
            pair.server.close()
        }

        listenerFactory.created.value[0].accept(pair.server)
        var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRecord)
        guard case .sendHello(let helloBytes, _) = try? initiator.start(nowMs: clock.nowMs()),
              let helloFrame = try? FrameCodec.decodeSingle(helloBytes, requireKnownType: true)
        else {
            XCTFail("Failed to build Hello")
            return
        }
        _ = await pair.client.writeFrame(helloFrame, isFinal: false, timeoutMs: 10_000)
        guard case .success(let chalFrame) = await pair.client.readFrame(timeoutMs: 10_000),
              case .readyForOffer = initiator.receiveChallenge(chalFrame, nowMs: clock.nowMs()),
              case .sendOffer(let offerBytes, _) = initiator.buildOffer(
                  session: UUID(),
                  sdp: Data("v=0\r\ns=offer\r\n".utf8),
                  nowMs: clock.nowMs()
              ),
              let offerFrame = try? FrameCodec.decodeSingle(offerBytes, requireKnownType: true)
        else {
            XCTFail("Failed to complete Hello/Challenge/Offer")
            return
        }
        _ = await pair.client.writeFrame(offerFrame, isFinal: false, timeoutMs: 10_000)

        await fulfillment(of: [offerExp], timeout: 10.0)
        guard let meta = offerMeta.value else {
            XCTFail("Missing offer metadata")
            return
        }

        let commitReturnedExp = expectation(description: "commitAnswer caller returned promptly")
        let taskInstalled = TestPauseGate()
        let answerTask = Task<Result<Void, SignalFailure>, Never> {
            await taskInstalled.pause()
            let res = await listener.commitAnswer(
                linkID: meta.linkID,
                ticket: meta.ticket,
                session: meta.session,
                sdp: Data("v=0\r\ns=ans\r\n".utf8)
            ) { _ in
                // Mirror ReceiverEffectRunner.disposeLinkLocked cancelling its own Answer task
                // synchronously inside the commit callback while emitting a rejection.
                answerTaskBox.value?.cancel()
                return .refuse(reply: .busy, failure: .busy)
            }
            commitReturnedExp.fulfill()
            return res
        }
        answerTaskBox.withLock { $0 = answerTask }
        taskInstalled.release()

        let queued = await pair.server.waitUntilFinalWriteQueued(timeoutMs: 10_000)
        guard queued else {
            XCTFail("Timed out waiting for held rejection write to be enqueued")
            answerTask.cancel()
            await listener.stop()
            return
        }
        await fulfillment(of: [commitReturnedExp], timeout: 10.0)

        // Transport write MUST still be alive (NOT truncated/closed by caller cancellation),
        // and onReplied MUST NOT have fired prematurely before the write actually finished.
        XCTAssertFalse(pair.server.isClosedSnapshot, "Committed rejection write must not be closed by caller cancellation")
        XCTAssertTrue(repliedEvents.value.isEmpty, "onReplied must report the actual transport write completion, not caller cancellation")

        // Now let the held final write finish draining to the client.
        XCTAssertTrue(pair.server.releaseHeldFinalWrite(), "Expected held rejection write to still be queued")

        let clientReply = await pair.client.readFrame(timeoutMs: 10_000)
        guard case .success(let replyFrame) = clientReply else {
            XCTFail("Expected client to receive complete signed Reject(.busy), got \(clientReply)")
            await listener.stop()
            return
        }
        let verified = initiator.receiveReply(replyFrame, nowMs: clock.nowMs())
        XCTAssertEqual(verified, .failed(.busy), "Client must verify intact signed Reject(.busy)")

        await fulfillment(of: [repliedExp], timeout: 10.0)
        XCTAssertEqual(repliedEvents.value.count, 1)
        if case .failure(.busy) = repliedEvents.value.first?.2 {
            // expected
        } else {
            XCTFail("Expected onReplied with .failure(.busy), got \(String(describing: repliedEvents.value))")
        }
        XCTAssertTrue(pair.server.isClosedSnapshot)
        let pending = await listener.pendingConnectionCount
        XCTAssertEqual(pending, 0)
        await listener.stop()
    }

    /// regression: when a caller cancels `commitAnswer` while a committed Answer write is in flight,
    /// the caller's wait returns promptly, while the transport write remains authority-owned and either
    /// delivers the full Answer or ends at its own `frameWaitTimeoutMs` write deadline with exactly-once `onReplied`.
    func testCommittedFinalAnswerSurvivesCallerCancellationAndEndsOnDeliveryOrWriteDeadline() async {
        // Subcase A: delivered after caller cancellation (driven on VirtualSignalingClock)
        do {
            let idR = DeviceID(bytes: Array(0x50...0x5F))!
            let idI = DeviceID(bytes: Array(0x40...0x4F))!
            let key = Data(repeating: 0x4B, count: 32)
            let revision = UUID()
            let serverRecord = PeerRecord(id: idI, revision: revision, name: "iPad", key: key, endpoint: nil)!
            let clientRecord = PeerRecord(id: idR, revision: revision, name: "Mac", key: key, endpoint: "100.64.0.1:47611")!
            let serverStore = InMemoryPairingStore(active: [serverRecord])
            let clock = VirtualSignalingClock()
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

            let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let listenerFactory = MockTransportListenerFactory()
            let offerExp = expectation(description: "subcase A offer")
            let offerMeta = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
            let repliedExp = expectation(description: "subcase A onReplied")
            repliedExp.assertForOverFulfill = true
            let repliedResults = LockedBox<[Result<Void, SignalFailure>]>([])

            let listener = SignalingListener(
                configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 2_000),
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(initialID)),
                interfaceProvider: StubInterfaceProvider([LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1")]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        offerMeta.withLock { $0 = (linkID, ticket, session) }
                        offerExp.fulfill()
                    },
                    onReplied: { _, _, result in
                        repliedResults.withLock { $0.append(result) }
                        repliedExp.fulfill()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: 47611)
            let pair = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12),
                serverBoundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11),
                holdServerFinalWrite: true,
                clock: clock
            )
            var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRecord)
            listenerFactory.created.value[0].accept(pair.server)
            let helloBytes = try! initiator.start(nowMs: clock.nowMs())
            guard case .sendHello(let hb, _) = helloBytes,
                  let hf = try? FrameCodec.decodeSingle(hb, requireKnownType: true)
            else { XCTFail("Hello encode failed"); return }
            _ = await pair.client.writeFrame(hf, isFinal: false, timeoutMs: 10_000)
            guard case .success(let cf) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .readyForOffer = initiator.receiveChallenge(cf, nowMs: clock.nowMs()),
                  case .sendOffer(let ob, _) = initiator.buildOffer(session: UUID(), sdp: Data("v=0\r\ns=oA\r\n".utf8), nowMs: clock.nowMs()),
                  let of = try? FrameCodec.decodeSingle(ob, requireKnownType: true)
            else { XCTFail("Offer setup failed"); return }
            _ = await pair.client.writeFrame(of, isFinal: false, timeoutMs: 10_000)
            await fulfillment(of: [offerExp], timeout: 10.0)
            let meta = offerMeta.value!

            let expectedAnswerSDP = Data("v=0\r\ns=committed-answer-A\r\n".utf8)
            let commitReturned = expectation(description: "subcase A caller returned")
            let commitTask = Task {
                let res = await listener.commitAnswer(
                    linkID: meta.linkID,
                    ticket: meta.ticket,
                    session: meta.session,
                    sdp: expectedAnswerSDP
                ) { _ in .commit }
                commitReturned.fulfill()
                return res
            }
            defer {
                commitTask.cancel()
                pair.client.close()
                pair.server.close()
            }

            let queued = await pair.server.waitUntilFinalWriteQueued(timeoutMs: 10_000)
            guard queued else {
                XCTFail("Subcase A: timed out waiting for final Answer write to be enqueued")
                commitTask.cancel()
                await listener.stop()
                return
            }
            commitTask.cancel()
            await fulfillment(of: [commitReturned], timeout: 10.0)
            let callerRes = await commitTask.value
            if case .failure(.cancelled) = callerRes {
                // expected caller wait cancellation
            } else {
                XCTFail("Expected caller wait to return .failure(.cancelled), got \(callerRes)")
            }
            XCTAssertFalse(pair.server.isClosedSnapshot, "Committed Answer must stay live after caller cancellation")
            XCTAssertTrue(repliedResults.value.isEmpty)

            XCTAssertTrue(pair.server.releaseHeldFinalWrite())
            let clientFrameRes = await pair.client.readFrame(timeoutMs: 10_000)
            guard case .success(let ansFrame) = clientFrameRes,
                  case .answer(_, let receivedSDP, let receivedRev) = initiator.receiveReply(ansFrame, nowMs: clock.nowMs())
            else {
                XCTFail("Expected intact committed Answer on client, got \(clientFrameRes)")
                await listener.stop()
                return
            }
            XCTAssertEqual(receivedSDP, expectedAnswerSDP)
            XCTAssertEqual(receivedRev, revision)

            await fulfillment(of: [repliedExp], timeout: 10.0)
            XCTAssertEqual(repliedResults.value.count, 1)
            if case .success = repliedResults.value[0] {
                // expected actual transport outcome
            } else {
                XCTFail("Expected onReplied .success(()), got \(repliedResults.value)")
            }
            XCTAssertTrue(pair.server.isClosedSnapshot)
            let pending = await listener.pendingConnectionCount
            XCTAssertEqual(pending, 0)
            await listener.stop()
        }

        // Subcase B: ends at its own write deadline after caller cancellation (driven on VirtualSignalingClock)
        do {
            let idR = DeviceID(bytes: Array(0x50...0x5F))!
            let idI = DeviceID(bytes: Array(0x40...0x4F))!
            let key = Data(repeating: 0x4C, count: 32)
            let revision = UUID()
            let serverRecord = PeerRecord(id: idI, revision: revision, name: "iPad", key: key, endpoint: nil)!
            let clientRecord = PeerRecord(id: idR, revision: revision, name: "Mac", key: key, endpoint: "100.64.0.1:47611")!
            let serverStore = InMemoryPairingStore(active: [serverRecord])
            let clock = VirtualSignalingClock()
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

            let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let listenerFactory = MockTransportListenerFactory()
            let offerExp = expectation(description: "subcase B offer")
            let offerMeta = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
            let repliedExp = expectation(description: "subcase B onReplied on write deadline")
            repliedExp.assertForOverFulfill = true
            let repliedResults = LockedBox<[Result<Void, SignalFailure>]>([])

            let listener = SignalingListener(
                configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 180),
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(initialID)),
                interfaceProvider: StubInterfaceProvider([LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1")]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        offerMeta.withLock { $0 = (linkID, ticket, session) }
                        offerExp.fulfill()
                    },
                    onReplied: { _, _, result in
                        repliedResults.withLock { $0.append(result) }
                        repliedExp.fulfill()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: 47611)
            let pair = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12),
                serverBoundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11),
                holdServerFinalWrite: true,
                clock: clock
            )
            var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRecord)
            listenerFactory.created.value[0].accept(pair.server)
            guard case .sendHello(let hb, _) = try? initiator.start(nowMs: clock.nowMs()),
                  let hf = try? FrameCodec.decodeSingle(hb, requireKnownType: true)
            else { XCTFail("Hello encode failed"); return }
            _ = await pair.client.writeFrame(hf, isFinal: false, timeoutMs: 10_000)
            guard case .success(let cf) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .readyForOffer = initiator.receiveChallenge(cf, nowMs: clock.nowMs()),
                  case .sendOffer(let ob, _) = initiator.buildOffer(session: UUID(), sdp: Data("v=0\r\ns=oB\r\n".utf8), nowMs: clock.nowMs()),
                  let of = try? FrameCodec.decodeSingle(ob, requireKnownType: true)
            else { XCTFail("Offer setup failed"); return }
            _ = await pair.client.writeFrame(of, isFinal: false, timeoutMs: 10_000)
            await fulfillment(of: [offerExp], timeout: 15.0)
            let meta = offerMeta.value!

            let commitReturned = expectation(description: "subcase B caller returned")
            let commitTask = Task {
                let res = await listener.commitAnswer(
                    linkID: meta.linkID,
                    ticket: meta.ticket,
                    session: meta.session,
                    sdp: Data("v=0\r\ns=ansB\r\n".utf8)
                ) { _ in .commit }
                commitReturned.fulfill()
                return res
            }
            defer {
                commitTask.cancel()
                pair.client.close()
                pair.server.close()
            }

            let queued = await pair.server.waitUntilFinalWriteQueued(timeoutMs: 15_000)
            guard queued else {
                XCTFail("Subcase B: timed out waiting for final Answer write to be enqueued")
                commitTask.cancel()
                await listener.stop()
                return
            }
            commitTask.cancel()
            await fulfillment(of: [commitReturned], timeout: 15.0)

            // Still open immediately after caller cancellation at virtual t = 0; then closes when virtual clock hits 180 ms.
            XCTAssertFalse(pair.server.isClosedSnapshot)
            clock.advanceAndFire(to: 180)
            await fulfillment(of: [repliedExp], timeout: 15.0)
            XCTAssertEqual(repliedResults.value.count, 1)
            if case .failure(.timeout) = repliedResults.value[0] {
                // expected write deadline expiry
            } else {
                XCTFail("Expected onReplied .failure(.timeout), got \(repliedResults.value)")
            }
            XCTAssertTrue(pair.server.isClosedSnapshot)
            let pending = await listener.pendingConnectionCount
            XCTAssertEqual(pending, 0)
            await listener.stop()
        }
    }

    /// regression: after caller cancellation detaches from a held final reply write,
    /// explicit boundary invalidation (`evictPeer`) and credential invalidation (`revokeDevice`)
    /// must still immediately close the socket, release the slot, and report `onReplied` once.
    func testCommittedFinalAnswerAfterCallerCancellationHonorsBoundaryAndCredentialInvalidation() async throws {
        for mode in ["evictPeer", "revokeDevice"] {
            let idR = DeviceID(bytes: Array(0x50...0x5F))!
            let idI = DeviceID(bytes: Array(0x40...0x4F))!
            let key = Data(repeating: 0x4D, count: 32)
            let revision = UUID()
            let serverRecord = PeerRecord(id: idI, revision: revision, name: "iPad", key: key, endpoint: nil)!
            let clientRecord = PeerRecord(id: idR, revision: revision, name: "Mac", key: key, endpoint: "100.64.0.1:47611")!
            let serverStore = InMemoryPairingStore(active: [serverRecord])
            let clock = ContinuousSignalingClock()
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

            let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let listenerFactory = MockTransportListenerFactory()
            let offerExp = expectation(description: "\(mode) offer")
            let offerMeta = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
            let repliedExp = expectation(description: "\(mode) onReplied on invalidation")
            repliedExp.assertForOverFulfill = true
            let repliedResults = LockedBox<[Result<Void, SignalFailure>]>([])

            let listener = SignalingListener(
                configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 5_000),
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(initialID)),
                interfaceProvider: StubInterfaceProvider([LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1")]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        offerMeta.withLock { $0 = (linkID, ticket, session) }
                        offerExp.fulfill()
                    },
                    onReplied: { _, _, result in
                        repliedResults.withLock { $0.append(result) }
                        repliedExp.fulfill()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: 47611)
            let pair = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12),
                serverBoundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11),
                holdServerFinalWrite: true
            )
            var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRecord)
            listenerFactory.created.value[0].accept(pair.server)
            guard case .sendHello(let hb, _) = try? initiator.start(nowMs: clock.nowMs()),
                  let hf = try? FrameCodec.decodeSingle(hb, requireKnownType: true)
            else { XCTFail("Hello encode failed"); return }
            _ = await pair.client.writeFrame(hf, isFinal: false, timeoutMs: 10_000)
            guard case .success(let cf) = await pair.client.readFrame(timeoutMs: 10_000),
                  case .readyForOffer = initiator.receiveChallenge(cf, nowMs: clock.nowMs()),
                  case .sendOffer(let ob, _) = initiator.buildOffer(session: UUID(), sdp: Data("v=0\r\ns=inv\r\n".utf8), nowMs: clock.nowMs()),
                  let of = try? FrameCodec.decodeSingle(ob, requireKnownType: true)
            else { XCTFail("Offer setup failed"); return }
            _ = await pair.client.writeFrame(of, isFinal: false, timeoutMs: 10_000)
            await fulfillment(of: [offerExp], timeout: 10.0)
            let meta = offerMeta.value!

            let commitReturned = expectation(description: "\(mode) caller returned")
            let commitTask = Task {
                let res = await listener.commitAnswer(
                    linkID: meta.linkID,
                    ticket: meta.ticket,
                    session: meta.session,
                    sdp: Data("v=0\r\ns=ans-inv\r\n".utf8)
                ) { _ in .commit }
                commitReturned.fulfill()
                return res
            }
            defer {
                commitTask.cancel()
                pair.client.close()
                pair.server.close()
            }

            let queued = await pair.server.waitUntilFinalWriteQueued(timeoutMs: 10_000)
            guard queued else {
                XCTFail("\(mode): timed out waiting for final Answer write to be enqueued")
                commitTask.cancel()
                await listener.stop()
                return
            }
            commitTask.cancel()
            await fulfillment(of: [commitReturned], timeout: 10.0)
            XCTAssertFalse(pair.server.isClosedSnapshot, "\(mode): write must remain live until explicit invalidation")

            if mode == "evictPeer" {
                await executor.evictPeer("100.64.0.20")
            } else {
                _ = try await executor.revokeDevice(revision: revision)
            }

            await fulfillment(of: [repliedExp], timeout: 10.0)
            XCTAssertEqual(repliedResults.value.count, 1)
            if case .failure(.cancelled) = repliedResults.value[0] {
                // expected immediate invalidation
            } else {
                XCTFail("\(mode): expected onReplied .failure(.cancelled), got \(repliedResults.value)")
            }
            XCTAssertTrue(pair.server.isClosedSnapshot)
            let pending = await listener.pendingConnectionCount
            XCTAssertEqual(pending, 0)
            await listener.stop()
        }
    }

    /// regression: `reconcile` must bound `identityProvider.currentIdentity()` by
    /// `listenerStartupTimeoutMs`, cancel the underlying provider work on expiry, and report `.unavailable`.
    func testReconcileIdentityQueryIsBoundedByStartupTimeoutAndCancelsProvider() async {
        let providerEntered = expectation(description: "reconcile identity query entered")
        let providerCancelled = expectation(description: "reconcile identity query cancelled on timeout")
        let providerExited = expectation(description: "reconcile identity query terminated cleanly")
        let fallbackGate = TestPauseGate()
        defer { fallbackGate.release() }

        let identityProvider = SequencedIdentityProvider { _ in
            defer { providerExited.fulfill() }
            try await Self.cancellablePause(
                fallbackGate: fallbackGate,
                onEntered: { providerEntered.fulfill() },
                onCancel: { providerCancelled.fulfill() }
            )
            return TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        }

        // Use SleepSimulatingClock so the 150 ms startup deadline cannot fire before providerEntered runs.
        let clock = SleepSimulatingClock(startMs: 1_000)
        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(listenerStartupTimeoutMs: 150),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            ]),
            listenerFactory: MockTransportListenerFactory(),
            clock: clock
        )

        let reconcileDone = expectation(description: "reconcile returned on identity timeout")
        let reconcileState = LockedBox<ListenerState?>(nil)
        let reconcileTask = Task {
            let (state, _) = await listener.reconcile(token: 1, port: 47611)
            reconcileState.withLock { $0 = state }
            reconcileDone.fulfill()
        }
        defer { reconcileTask.cancel() }

        await fulfillment(of: [providerEntered], timeout: 15.0)
        clock.advance(byMs: 150)
        await fulfillment(of: [reconcileDone, providerCancelled, providerExited], timeout: 15.0)

        if case .unavailable = reconcileState.value {
            // expected bounded failure
        } else {
            XCTFail("Expected .unavailable when reconcile identity query times out, got \(String(describing: reconcileState.value))")
        }
        await listener.stop()
    }

    /// regression: a superseding `reconcile`/`stop` must immediately cancel an earlier
    /// stalled reconcile's identity request and terminate its provider work without waiting for the timeout.
    func testSupersededReconcileCancelsStalledIdentityProviderImmediately() async {
        let providerEntered = expectation(description: "first reconcile identity query entered")
        let providerCancelled = expectation(description: "first reconcile identity query cancelled on supersede")
        let providerExited = expectation(description: "first reconcile identity query exited cleanly")
        let fallbackGate = TestPauseGate()
        defer { fallbackGate.release() }

        let identityProvider = SequencedIdentityProvider { _ in
            defer { providerExited.fulfill() }
            try await Self.cancellablePause(
                fallbackGate: fallbackGate,
                onEntered: { providerEntered.fulfill() },
                onCancel: { providerCancelled.fulfill() }
            )
            return TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        }

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(listenerStartupTimeoutMs: 5_000),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            ]),
            listenerFactory: MockTransportListenerFactory()
        )

        let firstDone = expectation(description: "superseded reconcile returned promptly")
        let firstTask = Task {
            _ = await listener.reconcile(token: 1, port: 47611)
            firstDone.fulfill()
        }
        defer { firstTask.cancel() }

        await fulfillment(of: [providerEntered], timeout: 10.0)

        // Supersede immediately with stop (token 2): must cancel provider work well under 5 s.
        let (stopState, _) = await listener.reconcile(token: 2, port: nil)
        XCTAssertEqual(stopState, .stopped)

        await fulfillment(of: [providerCancelled, providerExited, firstDone], timeout: 10.0)
        let current = await listener.currentState
        XCTAssertEqual(current, .stopped)
    }

    /// regression: peer-miss refresh cancels the shared provider request when all waiting
    /// subscribers disconnect (without waiting for the 5 s deadline), while keeping the shared request
    /// alive if another subscriber is still waiting, and verifies provider termination separately from slot release.
    func testPeerMissRefreshCancelsSharedProviderWhenLastSubscriberDisconnects() async {
        let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let refreshEntered = expectation(description: "shared peer-miss refresh entered")
        let refreshCancelled = expectation(description: "shared peer-miss refresh cancelled when last subscriber left")
        let refreshExited = expectation(description: "shared peer-miss provider exited cleanly")
        let cancelledFlag = LockedBox(false)
        let fallbackGate = TestPauseGate()
        defer { fallbackGate.release() }

        let identityProvider = SequencedIdentityProvider { callNumber in
            if callNumber == 1 {
                return initialID
            }
            defer { refreshExited.fulfill() }
            try await Self.cancellablePause(
                fallbackGate: fallbackGate,
                onEntered: { refreshEntered.fulfill() },
                onCancel: {
                    cancelledFlag.withLock { $0 = true }
                    refreshCancelled.fulfill()
                }
            )
            return initialID
        }
        let listenerFactory = MockTransportListenerFactory()
        let clock = SleepSimulatingClock(startMs: 1_000)
        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 5_000),
            codec: FakeServerCodec(),
            identityProvider: identityProvider,
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            ]),
            listenerFactory: listenerFactory,
            clock: clock
        )

        _ = await listener.reconcile(token: 1, port: 47611)
        let conn1 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.98",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.98", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        let conn2 = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.99",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        listenerFactory.created.value[0].accept(conn1)
        await fulfillment(of: [refreshEntered], timeout: 10.0)
        listenerFactory.created.value[0].accept(conn2)

        // Wait deterministically until conn2 has actually attached as a second subscriber on the shared refresh.
        let joinedDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < joinedDeadline {
            let subs = await listener.inFlightPeerRefreshSubscriberCount
            if subs == 2 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let subCountBeforeClose = await listener.inFlightPeerRefreshSubscriberCount
        XCTAssertEqual(subCountBeforeClose, 2, "Expected both peer-miss connections attached to the single shared refresh")
        let callCount = await identityProvider.callCount
        XCTAssertEqual(callCount, 2, "Second peer-miss connection should coalesce onto the in-flight refresh")

        // Closing only conn1 must release conn1's slot WITHOUT cancelling the shared refresh serving conn2.
        await listener.closeConnection(conn1.connectionID)
        let pendingAfterOne = await listener.pendingConnectionCount
        XCTAssertEqual(pendingAfterOne, 1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(cancelledFlag.value, "Shared refresh must stay alive while another subscriber is still waiting")

        // Closing conn2 (the last subscriber) must release its slot AND cancel/terminate the provider immediately.
        await listener.closeConnection(conn2.connectionID)
        let pendingAfterTwo = await listener.pendingConnectionCount
        XCTAssertEqual(pendingAfterTwo, 0)
        await fulfillment(of: [refreshCancelled, refreshExited], timeout: 10.0)
        await listener.stop()
    }

    /// regression: `BoundedIdentityRequest` has zero forwarding tasks — even if a misbehaving
    /// provider ignores cancellation and remains blocked, both a cancelled subscriber and a timed-out
    /// subscriber detach immediately (`activeSubscriberCount == 0`) with zero retained subscriber state
    /// BEFORE the provider returns.
    func testBoundedIdentityRequestDetachesSubscribersWithoutForwardingTaskLeak() async {
        final class SubscriberToken: @unchecked Sendable {}

        let providerEntered = expectation(description: "provider entered")
        let stuckGate = TestPauseGate()
        defer { stuckGate.release() }

        let unresponsiveProvider = SequencedIdentityProvider { _ in
            // Deliberately ignore cancellation to verify subscriber lifetime is completely decoupled.
            await stuckGate.pause { providerEntered.fulfill() }
            return TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        }

        let clock = SleepSimulatingClock(startMs: 1_000)
        let (request, sub1ID) = BoundedIdentityRequest.start(
            generation: 1,
            timeoutMs: 180,
            provider: unresponsiveProvider,
            clock: clock
        )
        guard let sub2ID = request.tryReserveSubscriber() else {
            XCTFail("Expected second subscriber reservation to succeed")
            return
        }

        await fulfillment(of: [providerEntered], timeout: 10.0)

        weak var weakToken1: SubscriberToken?
        weak var weakToken2: SubscriberToken?

        let sub1Done = expectation(description: "sub1 detached on cancel")
        let sub2Done = expectation(description: "sub2 detached on deadline")
        let sub1Outcome = LockedBox<IdentityWaitOutcome?>(nil)
        let sub2Outcome = LockedBox<IdentityWaitOutcome?>(nil)

        var sub1Task: Task<Void, Never>? = {
            let token1 = SubscriberToken()
            weakToken1 = token1
            return Task {
                let res = await request.awaitResult(subscriberID: sub1ID)
                _ = token1
                sub1Outcome.withLock { $0 = res }
                sub1Done.fulfill()
            }
        }()

        var sub2Task: Task<Void, Never>? = {
            let token2 = SubscriberToken()
            weakToken2 = token2
            return Task {
                let res = await request.awaitResult(subscriberID: sub2ID)
                _ = token2
                sub2Outcome.withLock { $0 = res }
                sub2Done.fulfill()
            }
        }()

        let registeredDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < registeredDeadline && request.activeSubscriberCount < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(request.activeSubscriberCount, 2)

        // Cancel subscriber 1 while provider is still stuck: must detach immediately without waiting on provider.
        sub1Task?.cancel()
        await fulfillment(of: [sub1Done], timeout: 10.0)
        sub1Task = nil
        if case .cancelled = sub1Outcome.value {
            // expected
        } else {
            XCTFail("Expected .cancelled for cancelled subscriber 1, got \(String(describing: sub1Outcome.value))")
        }
        XCTAssertEqual(request.activeSubscriberCount, 1)

        // Advance the virtual clock to the 180 ms deadline: subscriber 2 must detach BEFORE `stuckGate` is released.
        clock.advance(byMs: 180)
        await fulfillment(of: [sub2Done], timeout: 10.0)
        _ = await sub2Task?.value
        sub2Task = nil
        if case .timedOut = sub2Outcome.value {
            // expected
        } else {
            XCTFail("Expected .timedOut for subscriber 2, got \(String(describing: sub2Outcome.value))")
        }
        XCTAssertEqual(request.activeSubscriberCount, 0)
        XCTAssertTrue(request.isResolved)

        // Verify subscriber closures/tokens were actually released (no suspended forwarding task keeping them alive)
        // BEFORE releasing `stuckGate`.
        let deallocDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deallocDeadline && (weakToken1 != nil || weakToken2 != nil) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(weakToken1, "Cancelled subscriber task leaked while provider remained blocked")
        XCTAssertNil(weakToken2, "Timed-out subscriber task leaked while provider remained blocked")
    }

    /// regression: `waitUntilFinalWriteQueued(timeoutMs:)` must fail explicitly (returning `false`)
    /// both on timeout when no final write is enqueued and on endpoint close without queueing a final write.
    func testWaitUntilFinalWriteQueuedBoundsExpiryAndRejectsCloseWithoutEnqueue() async {
        // 1. Timeout when commit stalls before enqueueing
        do {
            let pair = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12),
                serverBoundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11),
                holdServerFinalWrite: true
            )
            defer {
                pair.client.close()
                pair.server.close()
            }
            let start = ContinuousClock.now
            let queued = await pair.server.waitUntilFinalWriteQueued(timeoutMs: 120)
            let elapsed = ContinuousClock.now - start
            XCTAssertFalse(queued, "Expected waitUntilFinalWriteQueued to return false on timeout")
            // Real-timer waitUntilFinalWriteQueued expiry: strict 1 s locally, 5 s under SKYMIC_SLOW_MACHINE=1.
            XCTAssertLessThan(
                elapsed,
                isSlowMachine ? .seconds(5) : .seconds(1),
                "Bounded enqueue prerequisite must return promptly on expiry (elapsed: \(elapsed))"
            )
        }

        // 2. Endpoint closes before any final write is queued -> must return false, not true
        do {
            let pair = LoopbackConnectionPair(
                clientBoundary: LinkBoundary(local: "100.64.0.20", remote: "100.64.0.1", index: 12),
                serverBoundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11),
                holdServerFinalWrite: true
            )
            defer {
                pair.client.close()
                pair.server.close()
            }
            let waiterTask = Task {
                await pair.server.waitUntilFinalWriteQueued(timeoutMs: 10_000)
            }
            try? await Task.sleep(for: .milliseconds(25))
            pair.server.close()
            let queued = await waiterTask.value
            XCTAssertFalse(queued, "Closing without enqueueing a final write must return false")
        }
    }

    // MARK: - sighang2 Real BSD Write-Permit Invalidation Regressions

    private static func makeRealBSDSocketPair(smallBuffers: Bool = false) throws -> (serverFD: Int32, clientFD: Int32) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        for fd in fds {
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
            if smallBuffers {
                var bufSize: Int32 = 4096
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            }
        }
        return (fds[0], fds[1])
    }

    private static func sendAllNonBlocking(fd: Int32, data: Data, timeoutSeconds: Double = 10.0) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if n > 0 {
                offset += n
                continue
            }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(2))
                continue
            }
            return false
        }
        return true
    }

    private static func readExactNonBlocking(fd: Int32, count: Int, timeoutSeconds: Double = 10.0) async -> Data? {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        var out = Data()
        out.reserveCapacity(count)
        var scratch = [UInt8](repeating: 0, count: 4096)
        while out.count < count {
            let toRead = min(count - out.count, scratch.count)
            let n = scratch.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, toRead, 0)
            }
            if n > 0 {
                out.append(contentsOf: scratch.prefix(n))
                continue
            }
            if n == 0 { return nil }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                if ContinuousClock.now >= deadline { return nil }
                try? await Task.sleep(for: .milliseconds(2))
                continue
            }
            return nil
        }
        return out
    }

    private static func readOneWireFrameNonBlocking(fd: Int32, timeoutSeconds: Double = 10.0) async -> WireFrame? {
        guard let header = await readExactNonBlocking(fd: fd, count: 4, timeoutSeconds: timeoutSeconds) else {
            return nil
        }
        let len = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        guard len >= 1, len <= Timing.maxFrameLength,
              let payload = await readExactNonBlocking(fd: fd, count: len, timeoutSeconds: timeoutSeconds)
        else {
            return nil
        }
        return WireFrame(rawType: payload[payload.startIndex], body: Data(payload.dropFirst()))
    }

    private static func drainUntilEOFNonBlocking(fd: Int32, timeoutSeconds: Double = 10.0) async -> Data {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutSeconds * 1_000))
        var out = Data()
        var scratch = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = scratch.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
            }
            if n > 0 {
                out.append(contentsOf: scratch.prefix(n))
                continue
            }
            if n == 0 { return out }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                if ContinuousClock.now >= deadline { return out }
                try? await Task.sleep(for: .milliseconds(5))
                continue
            }
            return out
        }
    }

    private static func drainAvailableNow(fd: Int32) -> Data {
        var out = Data()
        var scratch = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = scratch.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
            }
            if n > 0 {
                out.append(contentsOf: scratch.prefix(n))
                continue
            }
            if n < 0 && errno == EINTR { continue }
            return out
        }
    }

    private static func bsdOpsReturning(boundary: LinkBoundary) -> BSDSocketOps {
        var ops = BSDSocketOps.live
        ops.verifyBoundary = { _, _, _, _, _, _ in .success(boundary) }
        return ops
    }

    /// regression: with the real `BSDFramedConnection` serial write queue held across
    /// `revokeDevice` and `listener.stop()`, synchronously revoking the connection's write permit
    /// must reject the queued Answer before any byte is written to the BSD socket.
    func testBSDFramedConnectionQueuedAnswerRejectedWhenWriteQueueHeldAcrossRevokeAndStop() async throws {
        for mode in ["revokeDevice", "stop"] {
            let idR = DeviceID(bytes: Array(0x50...0x5F))!
            let idI = DeviceID(bytes: Array(0x40...0x4F))!
            let key = Data(repeating: 0x61, count: 32)
            let revision = UUID()
            let serverRecord = PeerRecord(id: idI, revision: revision, name: "iPad", key: key, endpoint: nil)!
            let clientRecord = PeerRecord(id: idR, revision: revision, name: "Mac", key: key, endpoint: "100.64.0.1:47611")!
            let serverStore = InMemoryPairingStore(active: [serverRecord])
            // Use SleepSimulatingClock so holding bsdQueue across revokeDevice/stop cannot race a 5 s write deadline.
            let clock = SleepSimulatingClock(startMs: 1_000)
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

            let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let listenerFactory = MockTransportListenerFactory()
            let offerExp = expectation(description: "\(mode) offer received")
            let offerMeta = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
            let repliedExp = expectation(description: "\(mode) onReplied")
            repliedExp.assertForOverFulfill = true
            let repliedResults = LockedBox<[Result<Void, SignalFailure>]>([])

            let listener = SignalingListener(
                configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 5_000),
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(initialID)),
                interfaceProvider: StubInterfaceProvider([LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1")]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        offerMeta.withLock { $0 = (linkID, ticket, session) }
                        offerExp.fulfill()
                    },
                    onReplied: { _, _, result in
                        repliedResults.withLock { $0.append(result) }
                        repliedExp.fulfill()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: 47611)

            let (serverFD, clientFD) = try Self.makeRealBSDSocketPair()
            defer { Darwin.close(clientFD) }
            let serverBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
            let bsdQueue = DispatchQueue(label: "test.bsd.write-permit.queued.\(mode)")
            let serverConn = BSDFramedConnection(
                acceptedFD: serverFD,
                expectedLocalAddress: "100.64.0.1",
                expectedInterfaceName: "utun4",
                expectedInterfaceIndex: 11,
                remoteIPv4Hint: "100.64.0.20",
                socketOps: Self.bsdOpsReturning(boundary: serverBoundary),
                queue: bsdQueue,
                clock: clock
            )

            var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRecord)
            listenerFactory.created.value[0].accept(serverConn)

            guard case .sendHello(let helloBytes, _) = try? initiator.start(nowMs: clock.nowMs()) else {
                XCTFail("\(mode): failed to build Hello")
                await listener.stop()
                return
            }
            let sentHello = await Self.sendAllNonBlocking(fd: clientFD, data: helloBytes)
            XCTAssertTrue(sentHello)
            guard let challengeFrame = await Self.readOneWireFrameNonBlocking(fd: clientFD),
                  case .readyForOffer = initiator.receiveChallenge(challengeFrame, nowMs: clock.nowMs()),
                  case .sendOffer(let offerBytes, _) = initiator.buildOffer(
                      session: UUID(),
                      sdp: Data("v=0\r\ns=bsd-queued\r\n".utf8),
                      nowMs: clock.nowMs()
                  )
            else {
                XCTFail("\(mode): failed Hello/Challenge/Offer over real BSD socket")
                await listener.stop()
                return
            }
            let sentOffer = await Self.sendAllNonBlocking(fd: clientFD, data: offerBytes)
            XCTAssertTrue(sentOffer)
            await fulfillment(of: [offerExp], timeout: 10.0)
            let meta = try XCTUnwrap(offerMeta.value)

            // Hold the real BSD connection's serial write queue inside the commit closure right before
            // `CoreCredentialExecutor` calls `conn.enqueueWriteFrame(...)`.
            let queueHeld = DispatchSemaphore(value: 0)
            let releaseQueue = DispatchSemaphore(value: 0)
            let queueReleasedFlag = LockedBox(false)
            defer {
                if queueReleasedFlag.withLock({ let was = $0; $0 = true; return !was }) {
                    releaseQueue.signal()
                }
            }
            let commitEntered = expectation(description: "\(mode) commit entered")

            let commitTask = Task {
                await listener.commitAnswer(
                    linkID: meta.linkID,
                    ticket: meta.ticket,
                    session: meta.session,
                    sdp: Data("v=0\r\ns=revoked-answer\r\n".utf8)
                ) { _ in
                    bsdQueue.async {
                        queueHeld.signal()
                        releaseQueue.wait()
                    }
                    _ = queueHeld.wait(timeout: .now() + .seconds(10))
                    commitEntered.fulfill()
                    return .commit
                }
            }
            defer { commitTask.cancel() }

            await fulfillment(of: [commitEntered], timeout: 10.0)
            // Wait until `CoreCredentialExecutor.commitAnswer` has finished enqueueing onto `bsdQueue`
            // and released the executor actor (proved by an actor hop completing on `executor`).
            _ = await executor.currentInstalledIdentity()

            // Revoke or stop while the real BSD write queue is STILL held!
            if mode == "revokeDevice" {
                _ = try await executor.revokeDevice(revision: revision)
            } else {
                await listener.stop()
            }

            // Now release the real BSD write queue and verify ZERO bytes of the Answer ever leave the socket.
            if queueReleasedFlag.withLock({ let was = $0; $0 = true; return !was }) {
                releaseQueue.signal()
            }

            let receivedBytes = await Self.drainUntilEOFNonBlocking(fd: clientFD, timeoutSeconds: 10.0)
            XCTAssertEqual(
                receivedBytes.count,
                0,
                "\(mode): queued Answer must never be transmitted on BSD socket after \(mode) returned (got \(receivedBytes.count) bytes)"
            )
            await fulfillment(of: [repliedExp], timeout: 10.0)
            XCTAssertEqual(repliedResults.value.count, 1)
            if case .failure(.cancelled) = repliedResults.value[0] {
                // expected
            } else {
                XCTFail("\(mode): expected onReplied .failure(.cancelled), got \(repliedResults.value)")
            }
            let pending = await listener.pendingConnectionCount
            XCTAssertEqual(pending, 0)
            await listener.stop()
        }
    }

    /// regression (EAGAIN retry path): when a real BSD socket partially sends an Answer
    /// and stalls on `EAGAIN`, revoking the write permit via `revokeDevice` or `listener.stop()`
    /// while the write queue is held must prevent the writable retry from sending any further bytes.
    func testBSDFramedConnectionEAGAINRetryRejectedWhenWritePermitRevokedAcrossRevokeAndStop() async throws {
        for mode in ["revokeDevice", "stop"] {
            let idR = DeviceID(bytes: Array(0x50...0x5F))!
            let idI = DeviceID(bytes: Array(0x40...0x4F))!
            let key = Data(repeating: 0x62, count: 32)
            let revision = UUID()
            let serverRecord = PeerRecord(id: idI, revision: revision, name: "iPad", key: key, endpoint: nil)!
            let clientRecord = PeerRecord(id: idR, revision: revision, name: "Mac", key: key, endpoint: "100.64.0.1:47611")!
            let serverStore = InMemoryPairingStore(active: [serverRecord])
            // Use SleepSimulatingClock so EAGAIN drain + revokeDevice/stop cannot race a 5 s write deadline.
            let clock = SleepSimulatingClock(startMs: 1_000)
            let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: serverStore, clock: clock)

            let initialID = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let listenerFactory = MockTransportListenerFactory()
            let offerExp = expectation(description: "\(mode) eagain offer received")
            let offerMeta = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)
            let repliedExp = expectation(description: "\(mode) eagain onReplied")
            repliedExp.assertForOverFulfill = true
            let repliedResults = LockedBox<[Result<Void, SignalFailure>]>([])

            let listener = SignalingListener(
                configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 5_000),
                executor: executor,
                identityProvider: StubIdentityProvider(defaultResponse: .success(initialID)),
                interfaceProvider: StubInterfaceProvider([LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1")]),
                listenerFactory: listenerFactory,
                clock: clock,
                callbacks: SignalingListenerCallbacks(
                    onOffer: { linkID, ticket, _, _, session, _, _ in
                        offerMeta.withLock { $0 = (linkID, ticket, session) }
                        offerExp.fulfill()
                    },
                    onReplied: { _, _, result in
                        repliedResults.withLock { $0.append(result) }
                        repliedExp.fulfill()
                    }
                )
            )
            _ = await listener.reconcile(token: 1, port: 47611)

            let (serverFD, clientFD) = try Self.makeRealBSDSocketPair(smallBuffers: true)
            defer { Darwin.close(clientFD) }
            let serverBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
            let bsdQueue = DispatchQueue(label: "test.bsd.write-permit.eagain.\(mode)")

            // Track EAGAIN -> writeSource retry and prove `close()` serializes with `send` and blocks
            // any subsequent retry after `revokeDevice` / `stop` returns.
            let answerStarted = LockedBox(false)
            let sawEAGAIN = LockedBox(false)
            let pausedFirstRetry = LockedBox(false)
            let retryEnteredSend = DispatchSemaphore(value: 0)
            let closeReturned = LockedBox(false)
            let sendsAfterCloseReturned = LockedBox(0)
            let answerBytesBeforeEAGAIN = LockedBox(0)
            let totalAnswerBytesSent = LockedBox(0)
            let connBox = LockedBox<BSDFramedConnection?>(nil)

            var ops = Self.bsdOpsReturning(boundary: serverBoundary)
            ops.sendBytes = { fd, ptr, len in
                if closeReturned.value {
                    sendsAfterCloseReturned.withLock { $0 += 1 }
                }
                if sawEAGAIN.value {
                    let isFirstRetry = pausedFirstRetry.withLock { already -> Bool in
                        if already { return false }
                        already = true
                        return true
                    }
                    if isFirstRetry {
                        // Signal test that the EAGAIN retry has entered `send`, then wait until
                        // `close()` has begun (`isClosedSnapshot`) or already returned (`closeReturned`)
                        // so this test is completely deterministic regardless of CPU load.
                        retryEnteredSend.signal()
                        let waitDeadline = ContinuousClock.now + .seconds(15)
                        while ContinuousClock.now < waitDeadline {
                            if closeReturned.value || (connBox.value?.isClosedSnapshot == true) {
                                break
                            }
                            usleep(1_000)
                        }
                        let n = Darwin.send(fd, ptr, min(len, 1), 0)
                        if n > 0 { totalAnswerBytesSent.withLock { $0 += n } }
                        return (n, n < 0 ? errno : 0)
                    }
                }
                let n = Darwin.send(fd, ptr, len, 0)
                let err = n < 0 ? errno : 0
                if answerStarted.value {
                    if n > 0 {
                        totalAnswerBytesSent.withLock { $0 += n }
                        if !sawEAGAIN.value {
                            answerBytesBeforeEAGAIN.withLock { $0 += n }
                        }
                    }
                    if n < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                        sawEAGAIN.withLock { $0 = true }
                    }
                }
                return (n, err)
            }

            let serverConn = BSDFramedConnection(
                acceptedFD: serverFD,
                expectedLocalAddress: "100.64.0.1",
                expectedInterfaceName: "utun4",
                expectedInterfaceIndex: 11,
                remoteIPv4Hint: "100.64.0.20",
                socketOps: ops,
                queue: bsdQueue,
                clock: clock
            )
            connBox.withLock { $0 = serverConn }

            var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRecord)
            listenerFactory.created.value[0].accept(serverConn)

            guard case .sendHello(let helloBytes, _) = try? initiator.start(nowMs: clock.nowMs()) else {
                XCTFail("\(mode): failed to build Hello")
                await listener.stop()
                return
            }
            let sentHello = await Self.sendAllNonBlocking(fd: clientFD, data: helloBytes)
            XCTAssertTrue(sentHello)
            guard let challengeFrame = await Self.readOneWireFrameNonBlocking(fd: clientFD),
                  case .readyForOffer = initiator.receiveChallenge(challengeFrame, nowMs: clock.nowMs()),
                  case .sendOffer(let offerBytes, _) = initiator.buildOffer(
                      session: UUID(),
                      sdp: Data("v=0\r\ns=bsd-eagain\r\n".utf8),
                      nowMs: clock.nowMs()
                  )
            else {
                XCTFail("\(mode): failed Hello/Challenge/Offer over real BSD socket")
                await listener.stop()
                return
            }
            let sentOffer = await Self.sendAllNonBlocking(fd: clientFD, data: offerBytes)
            XCTAssertTrue(sentOffer)
            await fulfillment(of: [offerExp], timeout: 10.0)
            let meta = try XCTUnwrap(offerMeta.value)

            // Large valid Answer (~48 KB) exceeds small AF_UNIX socket buffer so initial send hits real EAGAIN.
            let largeAnswerSDP = Data(("v=0\r\ns=eagain\r\n" + String(repeating: "a=x:0123456789\r\n", count: 3_000)).utf8)
            let expectedMinWireBytes = largeAnswerSDP.count + 50
            answerStarted.withLock { $0 = true }

            let commitTask = Task {
                await listener.commitAnswer(
                    linkID: meta.linkID,
                    ticket: meta.ticket,
                    session: meta.session,
                    sdp: largeAnswerSDP
                ) { _ in .commit }
            }
            defer { commitTask.cancel() }

            // Wait until initial send hits real kernel EAGAIN and arms the BSD write DispatchSource.
            let eagainDeadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < eagainDeadline && !sawEAGAIN.value {
                try? await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(sawEAGAIN.value, "\(mode): expected real kernel EAGAIN on small BSD socket buffer")
            XCTAssertTrue(repliedResults.value.isEmpty, "\(mode): large Answer must still be pending on EAGAIN")

            // Drain clientFD so the kernel makes serverFD writable and fires the real BSD write DispatchSource.
            let beforeRetry = Self.drainAvailableNow(fd: clientFD)
            XCTAssertGreaterThan(beforeRetry.count, 0)
            XCTAssertLessThan(beforeRetry.count, expectedMinWireBytes)

            // Wait until the EAGAIN retry has actually entered `send` on `bsdQueue`, then call revoke/stop.
            XCTAssertEqual(retryEnteredSend.wait(timeout: .now() + .seconds(10)), .success)

            if mode == "revokeDevice" {
                _ = try await executor.revokeDevice(revision: revision)
            } else {
                await listener.stop()
            }
            closeReturned.withLock { $0 = true }

            let afterClose = await Self.drainUntilEOFNonBlocking(fd: clientFD, timeoutSeconds: 10.0)
            XCTAssertEqual(
                sendsAfterCloseReturned.value,
                0,
                "\(mode): no retry send may run after \(mode) returned (saw \(sendsAfterCloseReturned.value) sends)"
            )
            XCTAssertEqual(
                totalAnswerBytesSent.value,
                answerBytesBeforeEAGAIN.value + 1,
                "\(mode): only the already-in-flight 1-byte send may succeed; zero subsequent retry bytes may be sent"
            )
            XCTAssertEqual(beforeRetry.count + afterClose.count, totalAnswerBytesSent.value)
            XCTAssertLessThan(beforeRetry.count + afterClose.count, expectedMinWireBytes)
            await fulfillment(of: [repliedExp], timeout: 10.0)
            XCTAssertEqual(repliedResults.value.count, 1)
            if case .failure(.cancelled) = repliedResults.value[0] {
                // expected
            } else {
                XCTFail("\(mode): expected onReplied .failure(.cancelled), got \(repliedResults.value)")
            }
            let pending = await listener.pendingConnectionCount
            XCTAssertEqual(pending, 0)
            await listener.stop()
        }
    }

    // MARK: - sighang2 Sleep-Inclusive Continuous-Clock Deadline Regressions

    /// regression: identity request, CLI invocation, and BSD queued write deadlines must use
    /// a sleep-inclusive clock and reject expired results before returning, installing, or sending.
    func testContinuousClockDeadlinesRejectExpiredIdentityAndWriteAcrossSimulatedSleep() async throws {
        // Subcase A: BoundedIdentityRequest rejects a pre-sleep result whose continuous-clock deadline expired during sleep.
        do {
            let sleepClock = SleepSimulatingClock(startMs: 10_000)
            let providerEntered = expectation(description: "identity provider entered")
            let releaseGate = TestPauseGate()
            defer { releaseGate.release() }

            let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
            let provider = SequencedIdentityProvider { _ in
                await releaseGate.pause { providerEntered.fulfill() }
                return identity
            }

            let (request, subID) = BoundedIdentityRequest.start(
                generation: 1,
                timeoutMs: 5_000,
                provider: provider,
                clock: sleepClock
            )
            await fulfillment(of: [providerEntered], timeout: 10.0)

            // Simulate 30 seconds of machine sleep (DispatchTime would NOT advance, sleepClock DOES advance).
            sleepClock.advance(byMs: 30_000)
            // Release late pre-sleep identity right away; continuous-clock expiry must reject it before delivery.
            releaseGate.release()

            let outcome = await request.awaitResult(subscriberID: subID)
            if case .timedOut = outcome {
                // expected
            } else {
                XCTFail("Subcase A: expected .timedOut after simulated sleep, got \(outcome)")
            }
        }

        // Subcase B: BSDFramedConnection rejects a queued write whose continuous-clock deadline expired during sleep
        // without transmitting a single byte on the BSD socket.
        do {
            let sleepClock = SleepSimulatingClock(startMs: 20_000)
            let (serverFD, clientFD) = try Self.makeRealBSDSocketPair()
            defer { Darwin.close(clientFD) }
            let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
            let bsdQueue = DispatchQueue(label: "test.bsd.sleep-deadline")
            let serverConn = BSDFramedConnection(
                acceptedFD: serverFD,
                expectedLocalAddress: "100.64.0.1",
                expectedInterfaceName: "utun4",
                expectedInterfaceIndex: 11,
                remoteIPv4Hint: "100.64.0.20",
                socketOps: Self.bsdOpsReturning(boundary: boundary),
                queue: bsdQueue,
                clock: sleepClock
            )
            let startRes = await serverConn.startAndResolveBoundary(
                timeoutMs: 5_000,
                interfaceProvider: StubInterfaceProvider([LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1")])
            )
            guard case .success = startRes else {
                XCTFail("Subcase B: expected startAndResolveBoundary success, got \(startRes)")
                return
            }

            // Hold bsdQueue so the queued write experiences simulated sleep before `send`.
            let queueHeld = DispatchSemaphore(value: 0)
            let releaseQueue = DispatchSemaphore(value: 0)
            bsdQueue.async {
                queueHeld.signal()
                releaseQueue.wait()
            }
            XCTAssertEqual(queueHeld.wait(timeout: .now() + .seconds(10)), .success)

            let writeExp = expectation(description: "expired write completed")
            let writeOutcome = LockedBox<Result<Void, SignalFailure>?>(nil)
            serverConn.enqueueWriteFrame(
                WireFrame(type: .rejectPlain, body: Data([0x04])),
                isFinal: true,
                timeoutMs: 5_000
            ) { result in
                writeOutcome.withLock { $0 = result }
                writeExp.fulfill()
            }

            // Advance continuous clock by 30 seconds (simulating sleep) while bsdQueue is held.
            sleepClock.advance(byMs: 30_000)
            releaseQueue.signal()

            await fulfillment(of: [writeExp], timeout: 10.0)
            if case .failure(.timeout) = writeOutcome.value {
                // expected
            } else {
                XCTFail("Subcase B: expected .failure(.timeout) for write expired across simulated sleep, got \(String(describing: writeOutcome.value))")
            }
            let received = await Self.drainUntilEOFNonBlocking(fd: clientFD, timeoutSeconds: 10.0)
            XCTAssertEqual(received.count, 0, "Subcase B: expired write must transmit 0 bytes after simulated sleep")
            serverConn.close()
        }

        #if os(macOS)
        // Subcase C: TailscaleCLIIdentityProvider rejects a valid JSON result whose continuous-clock
        // deadline expired across simulated sleep.
        do {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skymic-cli-sleep-deadline-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let scriptURL = tempDir.appendingPathComponent("tailscale")
            let script = """
            #!/bin/sh
            printf '%s\\n' '{"BackendState":"Running","Self":{"TailscaleIPs":["100.64.0.1"]},"Peer":{"n1":{"TailscaleIPs":["100.64.0.20"]}}}'
            exit 0
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let sleepClock = SleepSimulatingClock(startMs: 30_000)
            let jumped = LockedBox(false)
            let provider = TailscaleCLIIdentityProvider(
                executablePaths: [scriptURL.path],
                timeoutSeconds: 5.0,
                searchPATH: false,
                clock: sleepClock,
                readPipe: { fd, buf, count in
                    let n = Darwin.read(fd, buf, count)
                    if n > 0 && jumped.withLock({ let first = !$0; $0 = true; return first }) {
                        // Simulate 30 s of machine sleep before completion check runs.
                        sleepClock.advance(byMs: 30_000)
                    }
                    return n
                }
            )

            do {
                let id = try await provider.currentIdentity()
                XCTFail("Subcase C: expected TailscaleIdentityError.timedOut across simulated sleep, got \(id)")
            } catch let err as TailscaleIdentityError {
                XCTAssertEqual(err, .timedOut)
            }
        }
        #endif
    }

    /// sighang2 regression: cancelling the last subscriber must atomically transition the
    /// `BoundedIdentityRequest` to cancelled under the lock so no racing new subscriber can reserve
    /// a slot on the dying request and receive an erroneous `.cancelled` outcome.
    func testLastSubscriberCancellationAtomicallyTransitionsRequestBeforeNewSubscriberReserves() async {
        let validIdentity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let erroneousCancellations = LockedBox(0)
        let reservedAfterSoleCancel = LockedBox(0)

        // Subcase A: sole subscriber cancels; the instant `awaitResult` resumes `.cancelled`,
        // the request MUST already be atomically resolved (`tryReserveSubscriber() == nil`).
        for _ in 0..<200 {
            let gate = TestPauseGate()
            let provider = SequencedIdentityProvider { _ in
                await gate.pause()
                return validIdentity
            }
            let (request, sub1ID) = BoundedIdentityRequest.start(
                generation: 1,
                timeoutMs: 5_000,
                provider: provider,
                clock: SleepSimulatingClock(startMs: 1_000)
            )

            let sub1Task = Task<UInt64?, Never> {
                let outcome = await request.awaitResult(subscriberID: sub1ID)
                guard case .cancelled = outcome else { return nil }
                return request.tryReserveSubscriber()
            }

            let attachDeadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < attachDeadline && request.activeSubscriberCount == 0 {
                await Task.yield()
            }

            sub1Task.cancel()
            if let leakedSub = await sub1Task.value {
                reservedAfterSoleCancel.withLock { $0 += 1 }
                gate.release()
                if case .cancelled = await request.awaitResult(subscriberID: leakedSub) {
                    erroneousCancellations.withLock { $0 += 1 }
                }
            } else {
                gate.release()
            }
        }

        // Subcase B: concurrent racer reserving a second subscriber against last-subscriber cancel;
        // any subscriber whose `tryReserveSubscriber()` succeeds MUST get `.completed`, NEVER `.cancelled`.
        for _ in 0..<200 {
            let gate = TestPauseGate()
            let provider = SequencedIdentityProvider { _ in
                await gate.pause()
                return validIdentity
            }
            let (request, sub1ID) = BoundedIdentityRequest.start(
                generation: 1,
                timeoutMs: 5_000,
                provider: provider,
                clock: SleepSimulatingClock(startMs: 1_000)
            )

            let sub1Task = Task<Void, Never> {
                _ = await request.awaitResult(subscriberID: sub1ID)
            }
            let attachDeadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < attachDeadline && request.activeSubscriberCount == 0 {
                await Task.yield()
            }

            let racerTask = Task<IdentityWaitOutcome?, Never> {
                while !request.isResolved {
                    if let sub2 = request.tryReserveSubscriber() {
                        gate.release()
                        return await request.awaitResult(subscriberID: sub2)
                    }
                    await Task.yield()
                }
                return nil
            }

            sub1Task.cancel()
            await sub1Task.value
            gate.release()
            if let racerOutcome = await racerTask.value, case .cancelled = racerOutcome {
                erroneousCancellations.withLock { $0 += 1 }
            }
        }

        XCTAssertEqual(
            reservedAfterSoleCancel.value,
            0,
            "Request must already be atomically resolved before sole-subscriber cancellation resumes (saw \(reservedAfterSoleCancel.value) post-cancel reservations)"
        )
        XCTAssertEqual(
            erroneousCancellations.value,
            0,
            "New subscriber reserved concurrently with last-subscriber cancel must never receive erroneous .cancelled (saw \(erroneousCancellations.value))"
        )
    }

    /// sighang3-review regression: a cancelled reconcile (whether cancelled externally before a newer token
    /// arrives or superseded via `beginReconcile` advancing the generation before cancelling the previous
    /// identity request) must NEVER be read as an identity failure, must NEVER invalidate a healthy identity,
    /// and must let pending pairing and Offer connections finish cleanly.
    func testCancelledReconcileIdentityNeverInvalidatesHealthyIdentityOrClosesPendingConnections() async throws {
        let localID = DeviceID(bytes: Array(UInt8(0x31)...UInt8(0x40)))!
        let existingPeerID = DeviceID(bytes: Array(UInt8(0x11)...UInt8(0x20)))!
        let newPairPeerID = DeviceID(bytes: Array(UInt8(0x61)...UInt8(0x70)))!
        let existingRevision = UUID()
        let sharedKey = Data(repeating: 0x4A, count: 32)
        let sampleSDP = Data("v=0\r\no=- 1 1 IN IP4 100.64.0.1\r\ns=-\r\n".utf8)
        let sigClock = ContinuousSignalingClock()

        let store = InMemoryPairingStore()
        try store.replaceLocal(PeerRecord(id: existingPeerID, revision: existingRevision, name: "iPad", key: sharedKey, endpoint: nil)!)

        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: store,
            clock: sigClock,
            callbacks: CoreServerCallbacks()
        )
        defer { Task { await executor.stop() } }

        let healthyIdentity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let call2Entered = expectation(description: "reconcile token 2 entered identity query")
        let call2Cancelled = expectation(description: "reconcile token 2 identity query cancelled")
        let call3Entered = expectation(description: "reconcile token 3 entered identity query")
        let call3Cancelled = expectation(description: "reconcile token 3 identity query cancelled by beginReconcile(token: 4)")
        let call4Entered = expectation(description: "reconcile token 4 entered identity query")
        let fallbackGate2 = TestPauseGate()
        let fallbackGate3 = TestPauseGate()
        let gate4 = TestPauseGate()
        defer {
            fallbackGate2.release()
            fallbackGate3.release()
            gate4.release()
        }

        let identityProvider = SequencedIdentityProvider { callNumber in
            switch callNumber {
            case 1:
                return healthyIdentity
            case 2:
                try await Self.cancellablePause(
                    fallbackGate: fallbackGate2,
                    onEntered: { call2Entered.fulfill() },
                    onCancel: { call2Cancelled.fulfill() }
                )
                return healthyIdentity
            case 3:
                try await Self.cancellablePause(
                    fallbackGate: fallbackGate3,
                    onEntered: { call3Entered.fulfill() },
                    onCancel: { call3Cancelled.fulfill() }
                )
                return healthyIdentity
            default:
                call4Entered.fulfill()
                await gate4.pause()
                return healthyIdentity
            }
        }

        let listenerFactory = MockTransportListenerFactory()
        let stateHistory = LockedBox<[(UInt64, ListenerState)]>([])
        let offerBox = LockedBox<(linkID: UUID, ticket: UUID, session: UUID)?>(nil)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(frameWaitTimeoutMs: 30_000, listenerStartupTimeoutMs: 30_000),
            executor: executor,
            identityProvider: identityProvider,
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            ]),
            listenerFactory: listenerFactory,
            clock: sigClock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, _ in
                    stateHistory.withLock { $0.append((token, state)) }
                },
                onOffer: { linkID, ticket, _, _, session, _, _ in
                    offerBox.withLock { $0 = (linkID, ticket, session) }
                }
            )
        )
        defer { Task { await listener.stop() } }

        // 1. Boot listener (token 1) with healthy identity.
        let (bootState, _) = await listener.reconcile(token: 1, port: 47_611)
        if case .listening = bootState {} else {
            return XCTFail("Expected .listening on boot, got \(bootState)")
        }

        let connBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)
        let activeTransport = try XCTUnwrap(listenerFactory.created.value.first)

        func waitForSentFrame(
            on conn: MockSignalingConnection,
            at index: Int,
            timeoutSeconds: Double = 10.0
        ) async throws -> WireFrame {
            let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
            while ContinuousClock.now < deadline {
                let frames = conn.sentFrames
                if frames.count > index {
                    return frames[index].frame
                }
                if conn.isClosedSnapshot {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let frames = conn.sentFrames
            if frames.count > index {
                return frames[index].frame
            }
            throw NSError(domain: "SignalingListenerTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Timed out waiting for sent frame #\(index) (closed=\(conn.isClosedSnapshot), count=\(frames.count))"
            ])
        }

        // 2. Pending pairing exchange (PairInit -> PairResp, waiting for PairConfirmI).
        let issuedCode = try await executor.issuePairingCode()
        let pairClientStore = InMemoryPairingStore()
        let endpoint = try PairingEndpoint.parse("100.64.0.1:47611", allowDefaultPort: true)
        let pairClientCodec = CoreClientPairingCodec(
            localID: newPairPeerID,
            localName: "New iPad",
            endpoint: endpoint,
            code: issuedCode.code,
            store: pairClientStore,
            clock: sigClock
        )
        let pairInitOutbound = try await pairClientCodec.encodePairInit().get()
        let pairConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(connBoundary)
        )
        activeTransport.accept(pairConn)
        pairConn.pushIncoming(.success(pairInitOutbound.frame))

        let pairRespFrame = try await waitForSentFrame(on: pairConn, at: 0)
        XCTAssertEqual(pairRespFrame.rawType, FrameType.pairResp.rawValue)

        // 3. Pending authenticated Offer (Hello -> Challenge -> Offer, held awaiting commitAnswer).
        let sessionClientStore = InMemoryPairingStore()
        let macRecord = PeerRecord(id: localID, revision: existingRevision, name: "Mac", key: sharedKey, endpoint: "100.64.0.1:47611")!
        try sessionClientStore.replaceLocal(macRecord)
        let sessionClientCodec = CoreClientSessionCodec(localID: existingPeerID, pinnedPeer: macRecord, store: sessionClientStore, clock: sigClock)
        let helloOutbound = try await sessionClientCodec.encodeHello().get()
        let offerConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(connBoundary)
        )
        activeTransport.accept(offerConn)
        offerConn.pushIncoming(.success(helloOutbound.frame))

        let challengeFrame = try await waitForSentFrame(on: offerConn, at: 0)
        XCTAssertEqual(challengeFrame.rawType, FrameType.challenge.rawValue)
        _ = try await sessionClientCodec.verifyChallenge(challengeFrame, waitToken: helloOutbound.wait.token).get()

        let offerOutbound = try await sessionClientCodec.encodeOffer(session: UUID(), sdp: sampleSDP).get()
        offerConn.pushIncoming(.success(offerOutbound.frame))

        let offerDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < offerDeadline && offerBox.value == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let heldOffer = try XCTUnwrap(offerBox.value, "Expected authenticated Offer to be held")
        let pendingTickets0 = await listener.pendingTicketCount
        XCTAssertEqual(pendingTickets0, 1)

        // 4. Cancel reconcile token 2 while it is inside its identity request (before any newer token arrives):
        //    cancellation must NEVER be treated as an identity failure or invalidate the healthy identity.
        let reconcile2Task = Task {
            await listener.reconcile(token: 2, port: 47_611)
        }
        await fulfillment(of: [call2Entered], timeout: 10.0)
        reconcile2Task.cancel()
        await fulfillment(of: [call2Cancelled], timeout: 10.0)
        _ = await reconcile2Task.value

        let validAfterCancelledReconcile = await listener.isBoundaryValid(connBoundary)
        XCTAssertTrue(validAfterCancelledReconcile, "Cancelled reconcile must never invalidate healthy identity")
        let stateAfterCancel = await listener.currentState
        if case .listening = stateAfterCancel {} else {
            XCTFail("Listener must remain .listening after cancelled reconcile, got \(stateAfterCancel)")
        }
        XCTAssertFalse(pairConn.isClosedSnapshot, "Pending pairing connection must stay open")
        XCTAssertFalse(offerConn.isClosedSnapshot, "Pending Offer connection must stay open")
        let pendingTickets1 = await listener.pendingTicketCount
        XCTAssertEqual(pendingTickets1, 1)

        // 5. Non-stop replacement reconcile: token 3 inside identity request, token 4 arrives and supersedes via beginReconcile.
        let reconcile3Task = Task {
            await listener.reconcile(token: 3, port: 47_611)
        }
        await fulfillment(of: [call3Entered], timeout: 10.0)

        let reconcile4Task = Task {
            await listener.reconcile(token: 4, port: 47_611)
        }
        await fulfillment(of: [call3Cancelled, call4Entered], timeout: 10.0)
        _ = await reconcile3Task.value

        let validWhile4InFlight = await listener.isBoundaryValid(connBoundary)
        XCTAssertTrue(validWhile4InFlight, "Superseded reconcile token 3 must never invalidate healthy identity")
        XCTAssertFalse(pairConn.isClosedSnapshot)
        XCTAssertFalse(offerConn.isClosedSnapshot)

        gate4.release()
        let (state4, _) = await reconcile4Task.value
        if case .listening = state4 {} else {
            XCTFail("Expected .listening after replacement reconcile token 4, got \(state4)")
        }
        let sawUnavailable = stateHistory.value.contains { _, st in
            if case .unavailable = st { return true }
            return false
        }
        XCTAssertFalse(sawUnavailable, "Neither cancelled nor superseded reconcile may report .unavailable")
        XCTAssertEqual(listenerFactory.created.value.count, 1)

        // 6. Finish pending Offer connection cleanly.
        let commitRes = await listener.commitAnswer(
            linkID: heldOffer.linkID,
            ticket: heldOffer.ticket,
            session: heldOffer.session,
            sdp: sampleSDP
        ) { _ in .commit }
        if case .failure(let err) = commitRes {
            return XCTFail("Expected Offer Answer commit to succeed, got \(err)")
        }
        let answerFrame = try await waitForSentFrame(on: offerConn, at: 1)
        XCTAssertEqual(answerFrame.rawType, FrameType.answer.rawValue)
        let verifiedSDP = try await sessionClientCodec.verifyOfferReply(answerFrame, waitToken: offerOutbound.wait.token).get()
        XCTAssertEqual(verifiedSDP, sampleSDP)

        // 7. Finish pending pairing exchange cleanly.
        guard case let .sendAndContinue(confirmIFrame, confirmIWait) = await pairClientCodec.handleServerFrame(
            pairRespFrame,
            waitToken: pairInitOutbound.wait.token
        ) else {
            return XCTFail("Expected PairConfirmI after PairResp")
        }
        pairConn.pushIncoming(.success(confirmIFrame))

        let pairConfirmRFrame = try await waitForSentFrame(on: pairConn, at: 1)
        XCTAssertEqual(pairConfirmRFrame.rawType, FrameType.pairConfirmR.rawValue)

        guard case let .commitAndSendPairDone(_, pairDoneFrame) = await pairClientCodec.handleServerFrame(
            pairConfirmRFrame,
            waitToken: confirmIWait.token
        ) else {
            return XCTFail("Expected commitAndSendPairDone after PairConfirmR")
        }
        pairConn.pushIncoming(.success(pairDoneFrame))

        let promoteDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < promoteDeadline {
            if let loaded = try? store.load(),
               loaded.active.contains(where: { $0.id == newPairPeerID && $0.name == "New iPad" })
            {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let loaded = try store.load()
        XCTAssertTrue(
            loaded.active.contains { $0.id == newPairPeerID && $0.name == "New iPad" },
            "Pending pairing exchange must finish and promote the newly paired device"
        )
    }

    /// Cooperative cancellable pause that terminates immediately on Swift task cancellation
    /// (or when `fallbackGate` is released in teardown during red-phase failure cleanup).
    private static func cancellablePause(
        fallbackGate: TestPauseGate,
        onEntered: @escaping @Sendable () -> Void,
        onCancel: @escaping @Sendable () -> Void
    ) async throws {
        final class PauseState: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Void, any Error>?
            private var done = false

            func install(_ c: CheckedContinuation<Void, any Error>) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                cont = c
                return true
            }

            func finish(_ result: Result<Void, any Error>) {
                lock.lock()
                guard !done else {
                    lock.unlock()
                    return
                }
                done = true
                let c = cont
                cont = nil
                lock.unlock()
                c?.resume(with: result)
            }
        }

        let pauseState = PauseState()
        let fallbackWatcher = Task {
            await fallbackGate.pause()
            pauseState.finish(.success(()))
        }
        defer { fallbackWatcher.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    onEntered()
                    cont.resume(throwing: CancellationError())
                    return
                }
                if pauseState.install(cont) {
                    onEntered()
                } else {
                    onEntered()
                    cont.resume(returning: ())
                }
            }
        } onCancel: {
            onCancel()
            pauseState.finish(.failure(CancellationError()))
        }
    }
}

private actor PausingAdmissionAuthorityProxy: SignalingAdmissionAuthority {
    private let inner: CoreCredentialExecutor
    private var nextAttachHooksHook: (@Sendable () async -> Void)?
    private var nextInstallIdentityBeforeHook: (@Sendable () async -> Void)?
    private var nextInstallIdentityAfterHook: (@Sendable () async -> Void)?
    private var nextInstallFailureAfterHook: (@Sendable () async -> Void)?
    private var nextIsListenerActiveHook: (@Sendable () async -> Void)?
    private var nextStopHook: (@Sendable () async -> Void)?
    private var nextActivateHook: (@Sendable () async -> Void)?

    init(inner: CoreCredentialExecutor) {
        self.inner = inner
    }

    func pauseNextAttachListenerHooks(_ hook: @escaping @Sendable () async -> Void) {
        nextAttachHooksHook = hook
    }

    func pauseNextInstallReconcileIdentity(
        before: (@Sendable () async -> Void)? = nil,
        after: (@Sendable () async -> Void)? = nil
    ) {
        nextInstallIdentityBeforeHook = before
        nextInstallIdentityAfterHook = after
    }

    func pauseNextInstallIdentityFailureAfter(_ hook: @escaping @Sendable () async -> Void) {
        nextInstallFailureAfterHook = hook
    }

    func pauseNextIsListenerActive(_ hook: @escaping @Sendable () async -> Void) {
        nextIsListenerActiveHook = hook
    }

    func pauseNextMarkListenerStopped(_ hook: @escaping @Sendable () async -> Void) {
        nextStopHook = hook
    }

    func pauseNextActivateListener(_ hook: @escaping @Sendable () async -> Void) {
        nextActivateHook = hook
    }

    var pendingTicketCount: Int {
        get async { await inner.pendingTicketCount }
    }

    var inFlightPeerRefreshSubscriberCount: Int {
        get async { await inner.inFlightPeerRefreshSubscriberCount }
    }

    func attachListenerHooks(_ hooks: AdmissionAuthorityListenerHooks?) async {
        if let hook = nextAttachHooksHook {
            nextAttachHooksHook = nil
            await hook()
        }
        await inner.attachListenerHooks(hooks)
    }

    func beginIdentityQuery(reconcileGeneration: UInt64?) async -> UInt64 {
        await inner.beginIdentityQuery(reconcileGeneration: reconcileGeneration)
    }

    func installReconcileIdentity(generation: UInt64, identity: TailscaleIdentity) async -> AdmissionIdentityInstallOutcome {
        if let before = nextInstallIdentityBeforeHook {
            nextInstallIdentityBeforeHook = nil
            await before()
        }
        let outcome = await inner.installReconcileIdentity(generation: generation, identity: identity)
        if let after = nextInstallIdentityAfterHook {
            nextInstallIdentityAfterHook = nil
            await after()
        }
        return outcome
    }

    func installIdentityFailure(generation: UInt64) async -> AdmissionFailureInstallOutcome {
        let outcome = await inner.installIdentityFailure(generation: generation)
        if let after = nextInstallFailureAfterHook {
            nextInstallFailureAfterHook = nil
            await after()
        }
        return outcome
    }

    func invalidateIdentityUnconditionally(reconcileGeneration: UInt64?) async {
        await inner.invalidateIdentityUnconditionally(reconcileGeneration: reconcileGeneration)
    }

    func activateListener(
        generation: UInt64,
        reconcileGeneration: UInt64?,
        target: SignalingBoundTarget
    ) async -> Bool {
        if let hook = nextActivateHook {
            nextActivateHook = nil
            await hook()
        }
        return await inner.activateListener(
            generation: generation,
            reconcileGeneration: reconcileGeneration,
            target: target
        )
    }

    func markListenerStopped(
        newListenerGeneration: UInt64,
        reconcileGeneration: UInt64?,
        invalidateIdentity: Bool,
        notifyTicketCancellation: Bool
    ) async {
        if let hook = nextStopHook {
            nextStopHook = nil
            await hook()
        }
        await inner.markListenerStopped(
            newListenerGeneration: newListenerGeneration,
            reconcileGeneration: reconcileGeneration,
            invalidateIdentity: invalidateIdentity,
            notifyTicketCancellation: notifyTicketCancellation
        )
    }

    func isListenerActive(generation: UInt64, target: SignalingBoundTarget) async -> Bool {
        if let hook = nextIsListenerActiveHook {
            nextIsListenerActiveHook = nil
            await hook()
        }
        return await inner.isListenerActive(generation: generation, target: target)
    }

    func currentInstalledIdentity() async -> TailscaleIdentity? {
        await inner.currentInstalledIdentity()
    }

    func isBoundaryValid(_ boundary: LinkBoundary) async -> Bool {
        await inner.isBoundaryValid(boundary)
    }

    func isPeerCurrentlyAllowed(
        remoteIP: String,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64
    ) async -> Bool {
        await inner.isPeerCurrentlyAllowed(
            remoteIP: remoteIP,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration
        )
    }

    func beginOrJoinPeerRefresh(
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64,
        timeoutMs: UInt64,
        provider: any TailscaleIdentityProvider
    ) async -> PeerRefreshBeginOutcome {
        await inner.beginOrJoinPeerRefresh(
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration,
            timeoutMs: timeoutMs,
            provider: provider
        )
    }

    func completePeerRefresh(
        generation: UInt64,
        result: Result<TailscaleIdentity, Error>,
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64
    ) async -> PeerRefreshCompleteOutcome {
        await inner.completePeerRefresh(
            generation: generation,
            result: result,
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration
        )
    }

    func registerFallbackOfferTicket(
        linkID: UUID,
        ticket: UUID,
        offer: VerifiedOffer,
        exchangeID: UUID,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        connection: any SignalingConnection,
        watchState: OfferWatchStateBox,
        exchange: any ServerSignalingExchange
    ) async -> Bool {
        await inner.registerFallbackOfferTicket(
            linkID: linkID,
            ticket: ticket,
            offer: offer,
            exchangeID: exchangeID,
            boundary: boundary,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration,
            connection: connection,
            watchState: watchState,
            exchange: exchange
        )
    }

    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        frameWaitTimeoutMs: UInt64,
        commit: @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> AuthorityReplyCommitOutcome {
        await inner.commitAnswer(
            linkID: linkID,
            ticket: ticket,
            session: session,
            sdp: sdp,
            frameWaitTimeoutMs: frameWaitTimeoutMs,
            commit: commit
        )
    }

    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply,
        frameWaitTimeoutMs: UInt64
    ) async -> AuthorityReplyCommitOutcome {
        await inner.reject(
            linkID: linkID,
            ticket: ticket,
            session: session,
            reply: reply,
            frameWaitTimeoutMs: frameWaitTimeoutMs
        )
    }

    func cancelTicket(_ ticket: UUID) async -> (connectionID: UUID, connection: any SignalingConnection)? {
        await inner.cancelTicket(ticket)
    }

    func handleTicketDisconnect(ticket: UUID, reason: SignalFailure) async {
        await inner.handleTicketDisconnect(ticket: ticket, reason: reason)
    }

    func closeConnection(_ connectionID: UUID) async {
        await inner.closeConnection(connectionID)
    }
}

private struct PausingAuthorityServerCodec: AdmissionAuthorityBackedCodec {
    let inner: CoreServerSignalingCodec
    let proxy: PausingAdmissionAuthorityProxy
    var admissionAuthority: any SignalingAdmissionAuthority { proxy }

    func makeExchange(
        connectionID: UUID,
        boundary: LinkBoundary,
        firstFrameType: UInt8,
        closeConnection: @escaping @Sendable () -> Void
    ) async -> (any ServerSignalingExchange)? {
        await inner.makeExchange(
            connectionID: connectionID,
            boundary: boundary,
            firstFrameType: firstFrameType,
            closeConnection: closeConnection
        )
    }
}
