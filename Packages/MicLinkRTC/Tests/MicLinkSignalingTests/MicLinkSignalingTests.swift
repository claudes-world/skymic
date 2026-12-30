// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import MicLinkSignaling
import Network
import XCTest

final class MicLinkSignalingTests: XCTestCase {
    func testSignalingBuildsWithoutWebRTCAndUsesCoreTiming() {
        XCTAssertEqual(Timing.defaultPort, 47_611)
        XCTAssertEqual(Timing.maxFrameLength, 65_536)
        XCTAssertEqual(Timing.maxPendingConnections, 8)
        XCTAssertEqual(Timing.maxPendingConnectionsPerSource, 4)
        XCTAssertEqual(Timing.senderOpenTimeoutMs, 3_000)
        XCTAssertEqual(Timing.senderConnectStaggerMs, 400)
        XCTAssertEqual(Timing.senderMaxParallelConnects, 3)
        XCTAssertEqual(Timing.frameWaitTimeoutMs, 5_000)
        XCTAssertNotNil(NWParameters.tcp)
    }

    /// Public-API test (plain `import MicLinkSignaling`, NOT `@testable`):
    /// verifies standalone admission is impossible from product code and no public path
    /// accepts or promotes an Offer without an active authority-backed listener + `acceptOffer`.
    func testPublicAPIDisallowsStandaloneAdmissionAndRequiresAuthorityBackedListener() async throws {
        let clock = ContinuousSignalingClock()
        let idI = DeviceID(bytes: Array(0x40...0x4F))!
        let idR = DeviceID(bytes: Array(0x50...0x5F))!
        let revPending = UUID()
        let keyPending = Data(repeating: 0x5A, count: 32)
        let pendingRec = PeerRecord(id: idI, revision: revPending, name: "iPad", key: keyPending, endpoint: nil)!
        let store = InMemoryPairingStore(active: [], pending: pendingRec, expiry: Date().addingTimeInterval(300))

        let executor = CoreCredentialExecutor(localID: idR, localName: "Mac", store: store, clock: clock)
        let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.20", index: 11)

        // 1. Before any active listener + installed Tailscale identity, public openExchange MUST fail closed
        //    (never issue a standalone token).
        let openedBeforeAttach = await executor.openExchange(
            exchangeID: UUID(),
            kind: .session,
            boundary: boundary,
            closeConnection: {}
        )
        XCTAssertFalse(openedBeforeAttach.admitted, "Public openExchange must never issue a standalone admission token without an active listener")
        XCTAssertNil(openedBeforeAttach.token, "Public openExchange must return nil token when unattached/stopped")

        // 2. Product code builds SignalingListener ONLY with CoreCredentialExecutor or CoreServerSignalingCodec.
        let identity = TailscaleIdentity(selfAddress: "100.64.0.1", peerAddresses: ["100.64.0.20"])!
        let listenerByExecutor = SignalingListener(
            executor: executor,
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            ]),
            listenerFactory: MockTransportListenerFactory(),
            clock: clock
        )
        // Before reconcile activates the listener, openExchange STILL fails closed.
        let openedWhileStopped = await executor.openExchange(
            exchangeID: UUID(),
            kind: .session,
            boundary: boundary,
            closeConnection: {}
        )
        XCTAssertFalse(openedWhileStopped.admitted)
        XCTAssertNil(openedWhileStopped.token)

        let (state, _) = await listenerByExecutor.reconcile(token: 1, port: 47611)
        XCTAssertEqual(state, .listening(address: "100.64.0.1", index: 11, port: 47611))

        // Unallowed peer is rejected even while listener is active.
        let disallowed = await executor.openExchange(
            exchangeID: UUID(),
            kind: .session,
            boundary: LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 11),
            closeConnection: {}
        )
        XCTAssertFalse(disallowed.admitted)
        XCTAssertNil(disallowed.token)

        // Allowed peer succeeds ONLY while listener is active and identity permits it.
        let allowedID = UUID()
        let allowed = await executor.openExchange(
            exchangeID: allowedID,
            kind: .session,
            boundary: boundary,
            closeConnection: {}
        )
        XCTAssertTrue(allowed.admitted)
        XCTAssertNotNil(allowed.token)

        // Public `sessionHello` MUST NOT accept an Offer frame or promote a pending credential.
        let clientRec = PeerRecord(id: idR, revision: revPending, name: "Mac", key: keyPending, endpoint: "100.64.0.1:47611")!
        var initiator = SessionInitiator(localID: idI, pinnedPeer: clientRec)
        if case .sendHello(let helloBytes, _) = try initiator.start(nowMs: clock.nowMs()),
           let helloFrame = try? FrameCodec.decodeSingle(helloBytes, requireKnownType: true),
           case .sendAndContinue(let chalFrame, _) = await executor.sessionHello(exchangeID: allowedID, token: allowed.token, frame: helloFrame),
           case .readyForOffer = initiator.receiveChallenge(chalFrame, nowMs: clock.nowMs()),
           case .sendOffer(let offerBytes, _) = initiator.buildOffer(session: UUID(), sdp: Data("v=0\r\ns=x\r\n".utf8), nowMs: clock.nowMs()),
           let offerFrame = try? FrameCodec.decodeSingle(offerBytes, requireKnownType: true)
        {
            let secondHelloRes = await executor.sessionHello(exchangeID: allowedID, token: allowed.token, frame: offerFrame)
            XCTAssertEqual(secondHelloRes, .close, "Public sessionHello must reject Offer frames")
        } else {
            XCTFail("Expected Hello -> Challenge -> Offer build")
        }

        // Pending credential must remain untouched because acceptOffer was never called!
        let summary = try await executor.credentialSummary()
        XCTAssertNil(summary.activeRevision)
        XCTAssertEqual(summary.pendingRevision, revPending)

        await listenerByExecutor.stop()

        // Concrete CoreServerSignalingCodec initializer also remains available to product code.
        let executor2 = CoreCredentialExecutor(localID: idR, localName: "Mac2", store: InMemoryPairingStore(), clock: clock)
        let listenerByCoreCodec = SignalingListener(
            codec: CoreServerSignalingCodec(executor: executor2),
            identityProvider: StubIdentityProvider(defaultResponse: .success(identity)),
            interfaceProvider: StubInterfaceProvider([
                LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.0.1"),
            ]),
            listenerFactory: MockTransportListenerFactory(),
            clock: clock
        )
        let (state2, _) = await listenerByCoreCodec.reconcile(token: 1, port: 47612)
        XCTAssertEqual(state2, .listening(address: "100.64.0.1", index: 11, port: 47612))
        await listenerByCoreCodec.stop()
    }
}
