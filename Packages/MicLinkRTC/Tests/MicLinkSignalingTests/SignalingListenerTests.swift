// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
@testable import MicLinkSignaling
import XCTest

final class SignalingListenerTests: XCTestCase {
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
        await fulfillment(of: [offerHeld], timeout: 2.0)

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
        await fulfillment(of: [ticketCancelled], timeout: 2.0)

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
        try? await Task.sleep(for: .milliseconds(50))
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
        try? await Task.sleep(for: .milliseconds(80))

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
        try? await Task.sleep(for: .milliseconds(80))

        XCTAssertTrue(excessPerSource.isClosedSnapshot)
        XCTAssertTrue(excessGlobal.isClosedSnapshot)
        let pendingStillCap = await listener.pendingConnectionCount
        XCTAssertEqual(pendingStillCap, 8)

        // Closing one admitted connection frees a slot for the 5th source.
        admitted[0].simulatePeerDisconnect(.cancelled)
        try? await Task.sleep(for: .milliseconds(80))

        let newConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.15",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.15", index: 11))
        )
        mockListener.accept(newConn)
        try? await Task.sleep(for: .milliseconds(80))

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
        try? await Task.sleep(for: .milliseconds(80))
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
        await fulfillment(of: [offerReceived], timeout: 2.0)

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
        let codec = FakeServerCodec(offerBehavior: .delayThenAdmit(ms: 150))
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

        // Half-close the client while `exchange.handleFrame(offer)` is awaiting (exercising the production disconnect watch).
        try? await Task.sleep(for: .milliseconds(40))
        conn.simulatePeerHalfClose(.cancelled)
        try? await Task.sleep(for: .milliseconds(200))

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
        await fulfillment(of: [failureExp], timeout: 2.0)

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
        await fulfillment(of: [ticket20Exp, ticket21Exp], timeout: 2.0)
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
        await fulfillment(of: [cancel20Exp], timeout: 2.0)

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
        await fulfillment(of: [offerExp], timeout: 2.0)

        // Tailscale identity disappears; a peer-miss refresh from .99 triggers a failed refresh.
        await identityProvider.setDefault(.failure(TailscaleIdentityError.notRunning("Stopped")))
        let missConn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.99",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())]
        )
        mockListener.accept(missConn)

        await fulfillment(of: [cancelExp, failedExp], timeout: 2.0)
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
        let releaseCall2 = LockedBox<CheckedContinuation<Void, Never>?>(nil)

        let identityProvider = SequencedIdentityProvider { callNumber in
            switch callNumber {
            case 1:
                return initialID
            case 2:
                call2Entered.fulfill()
                await withCheckedContinuation { cont in
                    releaseCall2.withLock { $0 = cont }
                }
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
        await fulfillment(of: [call2Entered], timeout: 2.0)

        // While call 2 is in flight, run a newer reconcile (call 3) that replaces peers with [.21].
        let (reconcileState, _) = await listener.reconcile(token: 2, port: 47611)
        XCTAssertEqual(reconcileState, .listening(address: "100.64.0.1", index: 11, port: 47611))

        // Release stale call 2 (which returns [.20, .99]).
        releaseCall2.withLock { cont in
            let c = cont
            cont = nil
            return c
        }?.resume()
        try? await Task.sleep(for: .milliseconds(80))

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
        let releaseCall2 = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        let offer30Exp = expectation(description: "peer .30 admitted via newer peer-miss refresh")

        let identityProviderA = SequencedIdentityProvider { callNumber in
            switch callNumber {
            case 1:
                return initialID
            case 2:
                call2Entered.fulfill()
                await withCheckedContinuation { cont in
                    releaseCall2.withLock { $0 = cont }
                }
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
        await fulfillment(of: [call2Entered], timeout: 2.0)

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
        await fulfillment(of: [offer30Exp], timeout: 2.0)

        let valid20BeforeRelease = await listenerA.isBoundaryValid(boundary20)
        XCTAssertFalse(valid20BeforeRelease, "Peer .20 must be removed after newer peer-miss refresh")

        // Release older slow reconcile (call 2) returning stale [.20, .21].
        releaseCall2.withLock { cont in
            let c = cont
            cont = nil
            return c
        }?.resume()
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
        let releaseRefresh = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        let offer26Exp = expectation(description: "peer .26 admitted via installed current snapshot")
        let offer25Dispatched = LockedBox<Bool>(false)

        let identityProviderB = SequencedIdentityProvider { callNumber in
            switch callNumber {
            case 1:
                return baseID
            case 2:
                refreshEntered.fulfill()
                await withCheckedContinuation { cont in
                    releaseRefresh.withLock { $0 = cont }
                }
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
        await fulfillment(of: [refreshEntered], timeout: 2.0)
        // Second caller joins the same in-flight peer-miss refresh.
        mockListenerB.accept(conn26)
        try? await Task.sleep(for: .milliseconds(30))

        // Newer reconcile (call 3) installs [.10, .26] while call 2 is still in flight.
        _ = await listenerB.reconcile(token: 2, port: 47611)

        // Release stale call 2 ([.10, .25]).
        releaseRefresh.withLock { cont in
            let c = cont
            cont = nil
            return c
        }?.resume()

        await fulfillment(of: [offer26Exp], timeout: 2.0)
        try? await Task.sleep(for: .milliseconds(50))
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
        let releaseEncode = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        codec.encodeReplyHook.withLock {
            $0 = {
                encodeEntered.fulfill()
                await withCheckedContinuation { cont in
                    releaseEncode.withLock { $0 = cont }
                }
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
        await fulfillment(of: [offerExp], timeout: 2.0)

        let held = heldOffer.value!
        let replyTask = Task {
            await listener.commitAnswer(linkID: held.linkID, ticket: held.ticket, session: held.session, sdp: Data("v=0\r\n".utf8)) { _ in .commit }
        }
        await fulfillment(of: [encodeEntered], timeout: 2.0)

        // While encodeReply is suspended, remove peer .20 from the tailnet!
        await identityProvider.setDefault(.success(id2))
        _ = await listener.reconcile(token: 2, port: 47611)

        // Resume encodeReply -> must NOT send Answer!
        releaseEncode.withLock { cont in
            let c = cont
            cont = nil
            return c
        }?.resume()

        let replyOutcome = await replyTask.value
        await fulfillment(of: [repliedExp], timeout: 2.0)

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
        try? await Task.sleep(for: .milliseconds(60))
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
        await fulfillment(of: [invalidatedExp], timeout: 2.0)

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
        await fulfillment(of: [startEntered], timeout: 2.0)

        // Calling stop() while start() is suspended MUST cancel the starting listener!
        await listener.stop(token: 2)
        let mock = listenerFactory.created.value[0]
        XCTAssertTrue(mock.isStopped, "stop() must cancel an in-flight starting listener")

        let reconcileFinished = expectation(description: "superseded reconcile unblocked")
        Task {
            _ = await reconcileTask.value
            reconcileFinished.fulfill()
        }
        await fulfillment(of: [reconcileFinished], timeout: 1.5)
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
        let releaseStop = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        listenerFactory.nextStopGate.withLock {
            $0 = {
                stopEntered.fulfill()
                await withCheckedContinuation { cont in
                    releaseStop.withLock { $0 = cont }
                }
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
        await fulfillment(of: [stopEntered], timeout: 2.0)

        // While the failure teardown is suspended, a newer reconcile binds port 47612!
        let (s2, _) = await listener.reconcile(token: 2, port: 47612)
        XCTAssertEqual(s2, .listening(address: "100.64.0.1", index: 11, port: 47612))

        // Release the older failure teardown -> it must NOT overwrite state or fire stale onListenerFailed!
        releaseStop.withLock { cont in
            let c = cont
            cont = nil
            return c
        }?.resume()
        try? await Task.sleep(for: .milliseconds(80))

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
        XCTAssertLessThan(elapsed, .milliseconds(1_500), "Startup deadline must bound stalled start()")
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
        await fulfillment(of: [start1Entered], timeout: 2.0)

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
            await fulfillment(of: [stopPausedExp], timeout: 2.0)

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
            await fulfillment(of: [activatePausedExp], timeout: 2.0)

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
        let clock = ContinuousSignalingClock()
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
        // Total elapsed MUST stay under ~500 ms (NOT 220 + 320 = 540 ms) and report wait token 1!
        let conn = MockSignalingConnection(
            remoteIPv4Hint: "100.64.0.20",
            boundaryResult: .success(LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)),
            incomingFrames: [.success(makeFakeHelloFrame())],
            writeDelayMs: 220
        )

        let start = clock.nowMs()
        mockListener.accept(conn)
        while !conn.isClosedSnapshot && (clock.nowMs() - start) < 1_000 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let elapsedMs = clock.nowMs() - start

        XCTAssertTrue(conn.isClosedSnapshot)
        XCTAssertLessThan(elapsedMs, 500, "Late Challenge write (220 ms) must not extend 320 ms Offer deadline (elapsed: \(elapsedMs) ms)")
        try? await Task.sleep(for: .milliseconds(30))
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
            await fulfillment(of: [hooksPausedExp], timeout: 2.0)

            let r2Task = Task { await listener.reconcile(token: 2, port: 47612) }
            // Give r2 a moment to enter `reconcile` (allocating reconcileGen = 2 before awaiting hooks).
            try? await Task.sleep(for: .milliseconds(30))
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
            await fulfillment(of: [failPausedExp], timeout: 2.0)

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
            await fulfillment(of: [beforeInstallExp], timeout: 2.0)

            // Reconcile 2 installs identity failure (queryGen 2 -> currentIdentity = nil).
            let (s2, _) = await listener.reconcile(token: 2, port: 47611)
            if case .unavailable = s2 { } else { XCTFail("Expected unavailable from reconcile 2, got \(s2)") }

            // Let Reconcile 1 execute installReconcileIdentity(1) -> gets `.superseded(currentIdentity: nil)` and pauses!
            releaseBeforeInstall.withLock { c in let r = c; c = nil; return r }?.resume()
            await fulfillment(of: [afterInstallExp], timeout: 2.0)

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
            await fulfillment(of: [isActivePausedExp], timeout: 2.0)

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
            await fulfillment(of: [startEntered], timeout: 2.0)

            await executor.stop()
            await fulfillment(of: [teardownStoppedTransport], timeout: 2.0)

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
            await fulfillment(of: [startEntered], timeout: 2.0)

            gatedTransport.injectRuntimeFailure("ENETDOWN")
            await fulfillment(of: [failureReported], timeout: 2.0)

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
            await fulfillment(of: [startEntered], timeout: 2.0)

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
        await fulfillment(of: [offerExp], timeout: 2.0)
        let held = try XCTUnwrap(heldOffer.value)

        // Replace active credential through the transactional executor operation (which generates a fresh revision)
        // BEFORE requesting any Answer!
        let rev2 = try await executor.replaceCredential(id: idI, name: "iPad", key: key2)
        XCTAssertNotEqual(rev2, rev1)
        await fulfillment(of: [cancelledExp, credentialChangedExp], timeout: 2.0)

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
        let clock = ContinuousSignalingClock()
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
        let pair1 = LoopbackConnectionPair(clientBoundary: clientBoundary, serverBoundary: serverBoundary)
        mockListener.accept(pair1.server)

        var init1 = PairingInitiator(localID: idI, localName: "iPad", endpoint: endpoint, code: code, store: InMemoryPairingStore())
        guard case .sendFrame(let initBytes1, _) = init1.start(nowMs: clock.nowMs()),
              let initFrame1 = try? FrameCodec.decodeSingle(initBytes1)
        else {
            XCTFail("Expected PairInit")
            return
        }
        _ = await pair1.client.writeFrame(initFrame1, isFinal: false, timeoutMs: 1_000)
        guard case .success(let resp1) = await pair1.client.readFrame(timeoutMs: 1_000) else {
            XCTFail("Expected PairResp")
            return
        }
        XCTAssertEqual(resp1.rawType, FrameType.pairResp.rawValue)

        let activeEx = await executor.activePairingExchangeID
        XCTAssertEqual(activeEx, pair1.server.connectionID)

        let cancelStart = clock.nowMs()
        await executor.cancelPairingCode()
        // Peer reading for next event observes closure immediately (< 500 ms, NOT waiting 5 s)!
        let afterCancelRead = await pair1.client.readFrame(timeoutMs: 1_000)
        let cancelElapsed = clock.nowMs() - cancelStart
        XCTAssertEqual(afterCancelRead, .failure(.cancelled))
        XCTAssertLessThan(cancelElapsed, 500, "Cancelling pairing code must immediately close live TCP exchange")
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
        _ = await pair2.client.writeFrame(initFrame2, isFinal: false, timeoutMs: 1_000)
        guard case .success = await pair2.client.readFrame(timeoutMs: 1_000) else {
            XCTFail("Expected PairResp")
            return
        }
        pair2.client.close() // Drop TCP mid-exchange before PairConfirmI!
        try? await Task.sleep(for: .milliseconds(80))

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
        _ = await pair3.client.writeFrame(initFrame3, isFinal: false, timeoutMs: 1_000)
        guard case .success(let resp3) = await pair3.client.readFrame(timeoutMs: 1_000),
              case .sendFrame(let confirmIBytes3, _) = init3.receive(resp3, nowMs: clock.nowMs()),
              let confirmIFrame3 = try? FrameCodec.decodeSingle(confirmIBytes3)
        else {
            XCTFail("Expected PairResp and PairConfirmI")
            return
        }
        _ = await pair3.client.writeFrame(confirmIFrame3, isFinal: false, timeoutMs: 1_000)
        guard case .success(let confirmR3) = await pair3.client.readFrame(timeoutMs: 1_000) else {
            XCTFail("Expected PairConfirmR")
            return
        }
        XCTAssertEqual(confirmR3.rawType, FrameType.pairConfirmR.rawValue)

        // Send PairDone with a CORRUPTED tagKI -> responder must close silently WITHOUT sending PairReject!
        let badDone = WireFrame(type: .pairDone, body: Data(repeating: 0xEE, count: 32))
        _ = await pair3.client.writeFrame(badDone, isFinal: true, timeoutMs: 1_000)
        let afterBadDone = await pair3.client.readFrame(timeoutMs: 1_000)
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
                await fulfillment(of: [createdExp], timeout: 2.0)
            }

            // Remove peer .20 before makeExchange returns, then release makeExchange!
            _ = await listener.reconcile(token: 2, port: 47611)
            releaseBox.withLock { cont in
                let c = cont
                cont = nil
                return c
            }?.resume()

            let deadline = ContinuousClock.now + .milliseconds(1_500)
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
                await fulfillment(of: [createdExp], timeout: 2.0)
            }

            let connID = try XCTUnwrap(createdConnID.value)
            await listener.closeConnection(connID)
            releaseBox.withLock { cont in
                let c = cont
                cont = nil
                return c
            }?.resume()

            let deadline = ContinuousClock.now + .milliseconds(1_500)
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
            // Wait briefly so all 3 are registered and waiting in readFrame (taking no exchange slot).
            try? await Task.sleep(for: .milliseconds(30))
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
            let settleDeadline = clock.nowMs() &+ 1_000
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
            await heldChannel.negotiate(session: UUID(), offerSDP: Data("v=0\r\ns=held\r\n".utf8))
        }
        await fulfillment(of: [heldExp], timeout: 2.0)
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
            try? await Task.sleep(for: .milliseconds(25))
            let pendingCount = await listener.pendingConnectionCount
            XCTAssertEqual(pendingCount, 4, "1 held ticket + 2 losers + 1 winner must all fit within maxPendingConnectionsPerSource=4")

            let sessionClient = SignalingClient(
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

            let settleDeadline = clock.nowMs() &+ 1_000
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
        let releaseRefresh = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        let identityProvider = SequencedIdentityProvider { callNumber in
            if callNumber == 1 { return initialID }
            refreshEntered.fulfill()
            await withCheckedContinuation { cont in
                releaseRefresh.withLock { $0 = cont }
            }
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
        await fulfillment(of: [refreshEntered], timeout: 2.0)
        mockListener.accept(winnerConn)
        try? await Task.sleep(for: .milliseconds(30))

        // Release the single coalesced refresh and close the loser without sending anything.
        releaseRefresh.withLock { cont in
            let c = cont
            cont = nil
            return c
        }?.resume()
        loserConn.simulatePeerDisconnect(.cancelled)

        await fulfillment(of: [offerReceived], timeout: 2.0)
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
        await fulfillment(of: [firstEMFILEExp], timeout: 2.0)

        let stopClock = ContinuousClock()
        let stopStart = stopClock.now
        await listenerA.stop()
        let stopElapsed = stopStart.duration(to: stopClock.now)
        XCTAssertLessThan(
            stopElapsed,
            .milliseconds(500),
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
        await fulfillment(of: [runtimeFailureExp], timeout: 2.0)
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
        await fulfillment(of: [acceptedExp], timeout: 2.0)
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
        await fulfillment(of: [batchStartedExp], timeout: 2.0)
        let batchStopStart = stopClock.now
        await listenerD.stop()
        XCTAssertLessThan(batchStopStart.duration(to: stopClock.now), .milliseconds(500))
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
            timeoutMs: 1_000,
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

    private static func waitUntilListenerDrained(_ listener: SignalingListener, timeoutMs: Int64 = 1_500) async {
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
        let releaseAuth = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        codec.offerAuthHook.withLock {
            $0 = {
                authEntered.fulfill()
                await withCheckedContinuation { cont in
                    releaseAuth.withLock { $0 = cont }
                }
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
        await fulfillment(of: [authEntered], timeout: 2.0)

        // Perform a REAL graceful TCP half-close (FIN) and gate release on receiver-side EOF observation (no sleeps).
        XCTAssertEqual(Darwin.shutdown(fd, SHUT_WR), 0)
        await fulfillment(of: [receiverObservedEOF], timeout: 2.0)
        XCTAssertEqual(observedReason.value, .cancelled, "Receiver watch must observe EOF (.cancelled)")

        // Release Offer authentication -> server MUST detect the observed FIN and NOT dispatch onOffer.
        releaseAuth.withLock { cont in
            let c = cont
            cont = nil
            return c
        }?.resume()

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
                await fulfillment(of: [beforeAcceptEntered], timeout: 2.0)

                // Trigger real FIN or trailing byte and wait on RECEIVER-SIDE observation (NO sleeps!).
                if sendTrailingByte {
                    try Self.sendAll(fd: fd, data: Data([0xFF]))
                } else {
                    XCTAssertEqual(Darwin.shutdown(fd, SHUT_WR), 0)
                }
                await fulfillment(of: [receiverObserved], timeout: 2.0)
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

            let deadline = ContinuousClock.now + .milliseconds(1_500)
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

            let deadline = ContinuousClock.now + .milliseconds(1_500)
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
        let closedOutcome = Self.checkPeerClosed(fd: fds[0], maxElapsedMs: 1_000, allowReset: false)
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

        await fulfillment(of: [repliedExp], timeout: 3.0)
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

        // Wait briefly for server to finish reading final PairDone frame.
        try? await Task.sleep(for: .milliseconds(100))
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

        await fulfillment(of: [offer1Exp], timeout: 3.0)
        close(fd) // Client cancels by closing TCP!

        await fulfillment(of: [cancel1Exp], timeout: 3.0)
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
        await fulfillment(of: [offer2Exp], timeout: 3.0)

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
        await fulfillment(of: [offer3Exp], timeout: 3.0)

        // Send an illegal trailing byte after Offer while server holds the ticket.
        try Self.sendAll(fd: fd3, data: Data([0xFF]))
        await fulfillment(of: [cancel3Exp], timeout: 3.0)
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
        XCTAssertLessThan(elapsed, .milliseconds(1_500))
        await fulfillment(of: [ticketCancelledExp], timeout: 3.0)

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
        try Self.sendAll(fd: fdSlow, data: Data([0x10])) // type = Hello
        try? await Task.sleep(for: .milliseconds(120))
        try Self.sendAll(fd: fdSlow, data: Data(repeating: 0x01, count: 5))
        try? await Task.sleep(for: .milliseconds(100))
        try? Self.sendAll(fd: fdSlow, data: Data(repeating: 0x02, count: 5))

        _ = Self.assertPeerClosed(fd: fdSlow, maxElapsedMs: 500, allowReset: true)
        let totalElapsed = start.duration(to: clock.now)
        close(fdSlow)

        XCTAssertGreaterThanOrEqual(totalElapsed, .milliseconds(340))
        XCTAssertLessThan(
            totalElapsed,
            .milliseconds(640),
            "Frame deadline must NOT be extended by separated partial reads (elapsed: \(totalElapsed))"
        )

        // Confirm quota slot released.
        try? await Task.sleep(for: .milliseconds(80))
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
            try? await Task.sleep(for: .milliseconds(40))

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

            let settleDeadline = clock.nowMs() &+ 1_000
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
        switch checkPeerClosed(fd: fd, maxElapsedMs: maxElapsedMs, allowReset: allowReset) {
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
        var tv = timeval(tv_sec: 3, tv_usec: 0)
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
        provider: any TailscaleIdentityProvider
    ) async -> PeerRefreshBeginOutcome {
        await inner.beginOrJoinPeerRefresh(
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration,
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

    func finishInFlightWrite(connectionID: UUID) async {
        await inner.finishInFlightWrite(connectionID: connectionID)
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
