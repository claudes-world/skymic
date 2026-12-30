// SPDX-License-Identifier: MIT

import Foundation
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

private var isCIEnvironment: Bool {
    ProcessInfo.processInfo.environment["CI"]?.lowercased() == "true"
}

private struct StaticBoundaryChecker: BoundaryInterfaceChecking {
    let valid: Bool
    func verify(localAddress: String, interfaceIndex: UInt32) -> Bool { valid }
}

final class RTCBoundaryAndStatsTests: XCTestCase {
    private let sampleBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.20.1", index: 11)
    private let sampleFP = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"

    private func makeMatchingPair(state: String? = "succeeded", nominated: Bool = true) -> SelectedCandidatePairSnapshot {
        SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress,
            localPort: 51_000,
            localProtocol: "udp",
            localCandidateType: "host",
            localNetworkType: "vpn",
            remoteAddress: sampleBoundary.remoteAddress,
            remotePort: 52_000,
            remoteProtocol: "udp",
            remoteCandidateType: "host",
            state: state,
            nominated: nominated,
            currentRoundTripTimeMs: 4.0
        )
    }

    private func makeSnapshot(
        timestampUs: Double = 1_700_000_000_000_000,
        dtlsState: String? = "connected",
        iceState: String? = "connected",
        selectedPair: SelectedCandidatePairSnapshot?,
        remoteFP: String? = nil,
        inboundPacketsReceived: UInt64? = nil
    ) -> RTCStatisticsSnapshot {
        let inbound: AudioInboundStats? = inboundPacketsReceived.map { pkts in
            AudioInboundStats(
                packetsReceived: pkts,
                packetsLost: 0,
                packetsDiscarded: 0,
                bytesReceived: pkts * 80,
                jitterMs: 1.0,
                jitterBufferDelaySeconds: 0.02,
                jitterBufferEmittedCount: pkts,
                jitterBufferTargetDelaySeconds: 0.02,
                jitterBufferMinimumDelaySeconds: 0.01,
                concealedSamples: 0,
                silentConcealedSamples: 0,
                totalSamplesReceived: pkts * 960,
                totalSamplesDurationSeconds: Double(pkts) * 0.02,
                fecPacketsReceived: 0,
                fecPacketsDiscarded: 0,
                audioLevel: 0.2,
                codecID: nil
            )
        }
        return RTCStatisticsSnapshot(
            timestampUs: timestampUs,
            inboundAudio: inbound,
            outboundAudio: nil,
            negotiatedCodec: nil,
            transport: TransportStatsSnapshot(
                dtlsState: dtlsState,
                iceState: iceState,
                srtpCipher: "AES_CM_128_HMAC_SHA1_80",
                tlsVersion: "FEFD",
                localCertificateFingerprint: sampleFP,
                remoteCertificateFingerprint: remoteFP ?? sampleFP,
                selectedPair: selectedPair,
                bytesSent: 100,
                bytesReceived: 100
            ),
            roundTripTimeMs: 4.0,
            jitterMs: nil,
            remotePacketsLost: nil,
            remoteFractionLost: nil
        )
    }

    // MARK: - No fallback selected pair, require succeeded state and positive ICE evidence

    func testStatsParserDoesNotSubstituteArbitraryNominatedPairWhenSelectedCandidatePairIdMissingOrUnresolved() {
        let baseRecords: [String: RawRTCStatistic] = [
            "local-cand": RawRTCStatistic(id: "local-cand", type: "local-candidate", values: [
                "ip": .string(sampleBoundary.localAddress),
                "port": .int64(51_000),
                "protocol": .string("udp"),
                "candidateType": .string("host"),
            ]),
            "remote-cand": RawRTCStatistic(id: "remote-cand", type: "remote-candidate", values: [
                "ip": .string(sampleBoundary.remoteAddress),
                "port": .int64(52_000),
                "protocol": .string("udp"),
                "candidateType": .string("host"),
            ]),
            "pair-1": RawRTCStatistic(id: "pair-1", type: "candidate-pair", values: [
                "localCandidateId": .string("local-cand"),
                "remoteCandidateId": .string("remote-cand"),
                "state": .string("succeeded"),
                "nominated": .bool(true),
            ]),
        ]

        // Case A: transport omits `selectedCandidatePairId` completely.
        var missingID = baseRecords
        missingID["transport-0"] = RawRTCStatistic(id: "transport-0", type: "transport", values: [
            "dtlsState": .string("connected"),
            "iceState": .string("connected"),
        ])
        let snapMissing = RTCStatisticsParser.parse(timestampUs: 1_000_000, records: missingID)
        XCTAssertNil(snapMissing.transport?.selectedPair, "Parser must not fall back to arbitrary nominated pair when selectedCandidatePairId is missing")

        // Case B: transport has an unresolved `selectedCandidatePairId`.
        var unresolvedID = baseRecords
        unresolvedID["transport-0"] = RawRTCStatistic(id: "transport-0", type: "transport", values: [
            "dtlsState": .string("connected"),
            "iceState": .string("connected"),
            "selectedCandidatePairId": .string("does-not-exist"),
        ])
        let snapUnresolved = RTCStatisticsParser.parse(timestampUs: 1_000_000, records: unresolvedID)
        XCTAssertNil(snapUnresolved.transport?.selectedPair, "Parser must not fall back to arbitrary nominated pair when selectedCandidatePairId is unresolved")

        // Case C: transport explicitly selects `pair-1` -> resolved cleanly.
        var resolvedID = baseRecords
        resolvedID["transport-0"] = RawRTCStatistic(id: "transport-0", type: "transport", values: [
            "dtlsState": .string("connected"),
            "iceState": .string("connected"),
            "selectedCandidatePairId": .string("pair-1"),
        ])
        let snapResolved = RTCStatisticsParser.parse(timestampUs: 1_000_000, records: resolvedID)
        XCTAssertEqual(snapResolved.transport?.selectedPair?.localAddress, sampleBoundary.localAddress)
        XCTAssertEqual(snapResolved.transport?.selectedPair?.state, "succeeded")
    }

    func testAuthorizationRejectsDelegateFallbackUnsuccessfulPairAndMissingPositiveICEEvidence() throws {
        let fanOut = CaptureFanOut(initiallyActive: true)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        // Start recording on the sender adapter so `isAudioGateOpen` directly reflects audio-thread delivery readiness.
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)

        // Seed link with answer applied, peerConnectionConnected, iceConnected, AND a matching delegate pair cache.
        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: makeMatchingPair(state: "succeeded")
        )

        // 1. Stats snapshot has selectedPair == nil -> MUST NOT fall back to delegatePair!
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: nil))
        XCTAssertFalse(sender.isBoundaryVerified, "Gate must not open via delegatePair fallback when transport selectedPair is nil")
        XCTAssertFalse(sender.isAudioGateOpen)

        // 2. Stats snapshot has selectedPair with state == "in-progress" (not "succeeded") -> MUST stay closed!
        clockNs.withLock { $0 += 100_000_000 }
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair(state: "in-progress")))
        XCTAssertFalse(sender.isBoundaryVerified, "Gate must not open on an unsuccessful selected pair")
        XCTAssertFalse(sender.isAudioGateOpen)

        // 3. Stats snapshot has transport iceState == "checking" (not positive ICE evidence) -> MUST stay closed!
        clockNs.withLock { $0 += 100_000_000 }
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(iceState: "checking", selectedPair: makeMatchingPair(state: "succeeded")))
        XCTAssertFalse(sender.isBoundaryVerified, "Gate must not open without current positive ICE evidence")
        XCTAssertFalse(sender.isAudioGateOpen)

        // 4. Stats snapshot has transport iceState == nil -> MUST stay closed!
        clockNs.withLock { $0 += 100_000_000 }
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(iceState: nil, selectedPair: makeMatchingPair(state: "succeeded")))
        XCTAssertFalse(sender.isBoundaryVerified, "Gate must not open when transport iceState is absent")
        XCTAssertFalse(sender.isAudioGateOpen)

        // 5. Positive transport stats (iceState == "connected", dtlsState == "connected", succeeded matching UDP pair, matching FP) -> OPENS!
        clockNs.withLock { $0 += 100_000_000 }
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(iceState: "connected", selectedPair: makeMatchingPair(state: "succeeded")))
        XCTAssertTrue(sender.isBoundaryVerified, "Gate must open once all positive boundary transport stats hold")
        XCTAssertTrue(sender.isAudioGateOpen)
    }

    // MARK: - Synchronous gate invalidation and generation-tagged stats discard

    func testStaleStatisticsCannotRestoreReadinessOrReopenGateAfterPathChangeOrICEDrop() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        let fakeADM = FakeADMDelegate(); fakeADM.device = sender.captureAdapter
        XCTAssertTrue(sender.captureAdapter?.initialize(with: fakeADM) == true)
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)

        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        let goodSnapshot = makeSnapshot(timestampUs: 1_000_500, iceState: "connected", selectedPair: makeMatchingPair(state: "succeeded"))
        sender.evaluateBoundarySnapshotSyncForTesting(goodSnapshot)
        XCTAssertTrue(sender.isBoundaryVerified)
        XCTAssertTrue(sender.isAudioGateOpen)

        // Capture collection token BEFORE path change / ICE drop (simulating an outstanding stats request).
        let staleCollection = sender.authorization.beginStatisticsCollection()

        // Trigger path change (`recheckBoundary()`) while workQueue is blocked so we verify
        // SYNCHRONOUS gate closure before the queued handler even runs!
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        sender.blockWorkQueueForTesting(until: release, entered: entered)
        entered.wait()

        clockNs.withLock { $0 += 10_000_000 }
        sender.recheckBoundary()
        XCTAssertFalse(sender.isAudioGateOpen, "recheckBoundary() must close audio gate synchronously before workQueue runs")
        XCTAssertFalse(sender.isBoundaryVerified, "recheckBoundary() must invalidate verification synchronously")
        XCTAssertGreaterThan(sender.authorization.currentEpoch, staleCollection.epoch)

        let beforeDeliver = sender.captureAdapter?.deliveredCallbacks ?? -1
        let samples = [Int16](repeating: 400, count: 480)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, beforeDeliver, "Zero audio frames may pass after synchronous recheckBoundary() invalidation")

        // Also inject ICE `.disconnected` while workQueue is still blocked.
        clockNs.withLock { $0 += 10_000_000 }
        sender.injectIceConnectionStateForTesting(.disconnected)
        release.signal()

        // Evaluate the STALE outstanding stats collection from before path change + ICE drop.
        sender.evaluateBoundarySnapshotSyncForTesting(goodSnapshot, collection: staleCollection)
        XCTAssertFalse(sender.isICEConnectedForTesting, "Stale stats snapshot must NOT restore iceConnected after ICE disconnect")
        XCTAssertFalse(sender.isBoundaryVerified, "Stale stats snapshot must NOT restore boundaryVerified")
        XCTAssertFalse(sender.isAudioGateOpen, "Stale stats snapshot must NOT reopen capture gate")

        // Delegate must report ICE connected again (independent of statistics) AND fresh collection after cache lifetime restores authorization!
        sender.injectIceConnectionStateForTesting(.connected)
        clockNs.withLock { $0 += 100_000_000 }
        let freshSnapshot = makeSnapshot(timestampUs: 1_025_000, iceState: "connected", selectedPair: makeMatchingPair(state: "succeeded"))
        sender.evaluateBoundarySnapshotSyncForTesting(freshSnapshot)
        XCTAssertTrue(sender.isICEConnectedForTesting)
        XCTAssertTrue(sender.isBoundaryVerified)
        XCTAssertTrue(sender.isAudioGateOpen)
    }

    func testPairChangeClosesGateSynchronouslyBeforeWorkQueueRuns() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 2_000_000_000)
        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        let fakeADM = FakeADMDelegate(); fakeADM.device = sender.captureAdapter
        XCTAssertTrue(sender.captureAdapter?.initialize(with: fakeADM) == true)
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)

        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )
        let goodSnapshot = makeSnapshot(timestampUs: 2_000_500, iceState: "connected", selectedPair: makeMatchingPair(state: "succeeded"))
        sender.evaluateBoundarySnapshotSyncForTesting(goodSnapshot)
        XCTAssertTrue(sender.isAudioGateOpen)

        let collectionBeforePairChange = sender.authorization.beginStatisticsCollection()

        // Block workQueue, then deliver a selected-pair change callback!
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        sender.blockWorkQueueForTesting(until: release, entered: entered)
        entered.wait()

        clockNs.withLock { $0 += 10_000_000 }
        sender.injectSelectedPairForTesting(
            localSDP: "candidate:1 1 udp 2122260223 \(sampleBoundary.localAddress) 51000 typ host",
            remoteSDP: "candidate:2 1 udp 2122260223 \(sampleBoundary.remoteAddress) 52000 typ host"
        )

        // MUST be closed synchronously BEFORE workQueue handler executes!
        XCTAssertFalse(sender.isAudioGateOpen, "Pair change must close audio gate synchronously before queued handler runs")
        XCTAssertFalse(sender.isBoundaryVerified)
        XCTAssertGreaterThan(sender.authorization.currentEpoch, collectionBeforePairChange.epoch)

        let before = sender.captureAdapter?.deliveredCallbacks ?? -1
        let samples = [Int16](repeating: 400, count: 480)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks ?? -1, before)

        release.signal()

        // Obsolete stats from before the pair change must NOT reopen the gate!
        sender.evaluateBoundarySnapshotSyncForTesting(goodSnapshot, collection: collectionBeforePairChange)
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertFalse(sender.isBoundaryVerified)
    }

    // MARK: - No grace period on confirmed selected-pair mismatch

    func testSelectedPairMismatchClosesUnverifiedLinkImmediatelyWithNoGracePeriod() async throws {
        let fanOut = CaptureFanOut(initiallyActive: true)
        let config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        let closedExp = expectation(description: "closed on boundary violation")
        sender.onEvent = { event in
            if case .closed(.boundaryViolation) = event {
                closedExp.fulfill()
            }
        }

        // Link is NOT verified and ICE is NOT completed — an initial foreign selected pair MUST still close at once!
        let t0 = DispatchTime.now().uptimeNanoseconds
        sender.injectSelectedPairForTesting(
            localSDP: "candidate:1 1 udp 2122260223 192.0.2.16 51000 typ host",
            remoteSDP: "candidate:2 1 udp 2122260223 100.64.30.1 52000 typ prflx"
        )

        await fulfillment(of: [closedExp], timeout: 10.0)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let maxCloseMs = isCIEnvironment ? 2_000.0 : 200.0
        print(String(format: "PAIR_MISMATCH_CLOSE_PROOF elapsedMs=%.2f limitMs=%.1f ci=%@", elapsedMs, maxCloseMs, isCIEnvironment ? "true" : "false"))
        XCTAssertLessThan(elapsedMs, maxCloseMs, "Selected-pair mismatch must close immediately with no 300 ms grace period (elapsed: \(elapsedMs) ms, limit: \(maxCloseMs) ms)")
        sender.close()
        XCTAssertTrue(sender.isClosed)
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertEqual(sender.boundaryViolationCount, 1)
    }

    func testUnselectedForeignICECheckDoesNotCloseLinkWhileSelectedForeignPairClosesImmediately() throws {
        let fanOut = CaptureFanOut(initiallyActive: true)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // 1. Report contains an UNSELECTED foreign candidate-pair (not referenced by transport.selectedCandidatePairId):
        //    Must keep gate closed, NOT close the link!
        let baseForeignRecords: [String: RawRTCStatistic] = [
            "local-en0": RawRTCStatistic(id: "local-en0", type: "local-candidate", values: [
                "ip": .string("192.0.2.16"),
                "port": .int64(51_111),
                "protocol": .string("udp"),
                "candidateType": .string("host"),
            ]),
            "remote-nat": RawRTCStatistic(id: "remote-nat", type: "remote-candidate", values: [
                "ip": .string("100.64.30.1"),
                "port": .int64(52_222),
                "protocol": .string("udp"),
                "candidateType": .string("prflx"),
            ]),
            "pair-foreign": RawRTCStatistic(id: "pair-foreign", type: "candidate-pair", values: [
                "localCandidateId": .string("local-en0"),
                "remoteCandidateId": .string("remote-nat"),
                "state": .string("in-progress"),
                "nominated": .bool(false),
            ]),
        ]
        var unselectedRecords = baseForeignRecords
        unselectedRecords["transport-0"] = RawRTCStatistic(id: "transport-0", type: "transport", values: [
            "dtlsState": .string("connecting"),
            "iceState": .string("checking"),
        ])
        let unselectedSnap = RTCStatisticsParser.parse(timestampUs: 1_000_000, records: unselectedRecords)
        sender.evaluateBoundarySnapshotSyncForTesting(unselectedSnap)
        XCTAssertFalse(sender.isClosed, "Unselected ICE check must NOT trigger selected-pair violation closure")
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertEqual(sender.boundaryViolationCount, 0)

        // 2. Now transport selects `pair-foreign` via `selectedCandidatePairId` -> MUST close immediately!
        clockNs.withLock { $0 += 100_000_000 }
        var selectedRecords = baseForeignRecords
        selectedRecords["transport-0"] = RawRTCStatistic(id: "transport-0", type: "transport", values: [
            "dtlsState": .string("connecting"),
            "iceState": .string("connected"),
            "selectedCandidatePairId": .string("pair-foreign"),
        ])
        let selectedSnap = RTCStatisticsParser.parse(timestampUs: 1_100_000, records: selectedRecords)
        sender.evaluateBoundarySnapshotSyncForTesting(selectedSnap)
        XCTAssertTrue(sender.isClosed, "Selected foreign pair in transport stats must close immediately with no grace period")
        XCTAssertEqual(sender.boundaryViolationCount, 1)
    }

    // MARK: - Early statistics requests blocked before DTLS/PeerConnection connects

    func testPreConnectFetchStatisticsAndRecheckBoundaryDoNotQueryPeerConnectionAndDeferVerification() async throws {
        let fanOut = CaptureFanOut(initiallyActive: true)
        let config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        // Before PeerConnection connects, fetchStatistics() MUST return nil without querying pc.statistics!
        let earlyStats = await sender.fetchStatistics()
        XCTAssertNil(earlyStats, "fetchStatistics() must return unavailable (nil) before connection")
        XCTAssertEqual(sender.statisticsQueryCountForTesting, 0, "pc.statistics must never be called before connection")

        // Before connection, recheckBoundary() must defer verification rather than calling pc.statistics!
        sender.recheckBoundary()
        await sender.flushWorkQueueForTesting()

        XCTAssertEqual(sender.statisticsQueryCountForTesting, 0, "recheckBoundary() must not call pc.statistics before connection")
        XCTAssertTrue(sender.isVerificationPendingForTesting, "recheckBoundary() before connection must mark verificationPending")
    }

    // MARK: - Concurrent / duplicate / out-of-order negotiation guard

    func testConcurrentAndOutOfOrderNegotiationsRejectedWithoutStrandingCallers() async throws {
        let localIP = ProcessInfo.processInfo.environment["MICLINK_TAILSCALE_IP"] ?? "100.64.10.1"
        guard let localIndex = SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: localIP) else {
            throw XCTSkip("Set MICLINK_TAILSCALE_IP to a local Tailscale IPv4 address to run this live test")
        }
        let boundary = LinkBoundary(local: localIP, remote: localIP, index: localIndex)
        let fanOut = CaptureFanOut(initiallyActive: true)
        let router = PlayoutRouter()

        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router)
        defer { sender.close(); receiver.close() }

        // 1. Out-of-order applyAnswer BEFORE prepareOffer must be rejected immediately with .busy.
        let prematureApply = await sender.applyAnswer(Data("v=0\r\n".utf8))
        guard case .failure(.busy) = prematureApply else {
            XCTFail("Expected .busy for out-of-order applyAnswer before prepareOffer, got \(prematureApply)")
            return
        }

        // 2. Concurrent prepareOffer() calls: exactly one succeeds, the second fails with .busy, neither hangs!
        async let firstOfferTask = sender.prepareOffer()
        async let secondOfferTask = sender.prepareOffer()
        let (offerRes1, offerRes2) = await (firstOfferTask, secondOfferTask)

        let preparedOffer: PreparedSDP
        switch (offerRes1, offerRes2) {
        case (.success(let p), .failure(.busy)), (.failure(.busy), .success(let p)):
            preparedOffer = p
        default:
            XCTFail("Expected one success and one .busy from concurrent prepareOffer(), got (\(offerRes1), \(offerRes2))")
            return
        }

        // 3. Duplicate prepareOffer() after offerPrepared must fail with .busy.
        let dupOffer = await sender.prepareOffer()
        guard case .failure(.busy) = dupOffer else {
            XCTFail("Expected .busy for duplicate prepareOffer, got \(dupOffer)")
            return
        }

        // 4. Concurrent acceptOfferAndPrepareAnswer() on receiver: one succeeds, one gets .busy, neither hangs!
        async let firstAnsTask = receiver.acceptOfferAndPrepareAnswer(preparedOffer.sdpData)
        async let secondAnsTask = receiver.acceptOfferAndPrepareAnswer(preparedOffer.sdpData)
        let (ansRes1, ansRes2) = await (firstAnsTask, secondAnsTask)

        let preparedAnswer: PreparedSDP
        switch (ansRes1, ansRes2) {
        case (.success(let p), .failure(.busy)), (.failure(.busy), .success(let p)):
            preparedAnswer = p
        default:
            XCTFail("Expected one success and one .busy from concurrent acceptOfferAndPrepareAnswer(), got (\(ansRes1), \(ansRes2))")
            return
        }

        // 5. Concurrent applyAnswer() on sender: one succeeds, one gets .busy!
        async let apply1 = sender.applyAnswer(preparedAnswer.sdpData)
        async let apply2 = sender.applyAnswer(preparedAnswer.sdpData)
        let (aRes1, aRes2) = await (apply1, apply2)
        switch (aRes1, aRes2) {
        case (.success, .failure(.busy)), (.failure(.busy), .success):
            break
        default:
            XCTFail("Expected one success and one .busy from concurrent applyAnswer(), got (\(aRes1), \(aRes2))")
            return
        }

        // 6. Post-negotiation duplicate calls must all fail with .busy.
        if case .failure(.busy) = await sender.applyAnswer(preparedAnswer.sdpData) {} else {
            XCTFail("Expected .busy for duplicate applyAnswer after negotiated")
        }
        if case .failure(.busy) = await receiver.acceptOfferAndPrepareAnswer(preparedOffer.sdpData) {} else {
            XCTFail("Expected .busy for duplicate acceptOfferAndPrepareAnswer after negotiated")
        }
    }

    // MARK: - Reject partially-reliable ctl channels and close on pre-open channel closure

    func testIncomingControlChannelRejectsLimitedRetransmitsOrPacketLifeTime() async throws {
        let router = PlayoutRouter()

        // Helper creating a real LKRTCDataChannel with custom reliability limits on an isolated peer.
        func makeChannel(maxRetransmits: Int32, maxPacketLifeTime: Int32) throws -> (LKRTCPeerConnectionFactory, LKRTCPeerConnection, LKRTCDataChannel) {
            let dummyDevice = PlayoutDeviceAdapter()
            let factory = RTCFactoryConfig.makeFactory(audioDevice: dummyDevice)
            let pcConfig = try RTCFactoryConfig.makePeerConfiguration()
            guard let pc = factory.peerConnection(with: pcConfig, constraints: RTCFactoryConfig.makeEmptyConstraints(), delegate: nil) else {
                throw SignalFailure.internalError
            }
            let dcConfig = LKRTCDataChannelConfiguration()
            dcConfig.isOrdered = true
            dcConfig.maxRetransmits = maxRetransmits
            dcConfig.maxPacketLifeTime = maxPacketLifeTime
            dcConfig.isNegotiated = false
            dcConfig.protocol = ""
            guard let dc = pc.dataChannel(forLabel: "ctl", configuration: dcConfig) else {
                pc.close()
                throw SignalFailure.internalError
            }
            return (factory, pc, dc)
        }

        // Case 1: Ordered channel with limited maxRetransmits = 3 MUST be rejected with .malformed!
        do {
            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router)
            let closedExp = expectation(description: "limited retransmits rejected")
            receiver.onEvent = { event in
                if case .closed(.malformed) = event { closedExp.fulfill() }
            }
            let (factory, pc, dc) = try makeChannel(maxRetransmits: 3, maxPacketLifeTime: -1)
            defer {
                dc.close(); pc.close(); withExtendedLifetime(factory) {}
                receiver.close()
            }
            XCTAssertEqual(dc.maxRetransmits, 3)
            receiver.injectIncomingDataChannelForTesting(dc)
            await fulfillment(of: [closedExp], timeout: 10.0)
            receiver.close()
            XCTAssertTrue(receiver.isClosed)
        }

        // Case 2: Ordered channel with limited maxPacketLifeTime = 250 MUST be rejected with .malformed!
        do {
            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router)
            let closedExp = expectation(description: "limited packetLifeTime rejected")
            receiver.onEvent = { event in
                if case .closed(.malformed) = event { closedExp.fulfill() }
            }
            let (factory, pc, dc) = try makeChannel(maxRetransmits: -1, maxPacketLifeTime: 250)
            defer {
                dc.close(); pc.close(); withExtendedLifetime(factory) {}
                receiver.close()
            }
            XCTAssertEqual(dc.maxPacketLifeTime, 250)
            receiver.injectIncomingDataChannelForTesting(dc)
            await fulfillment(of: [closedExp], timeout: 10.0)
            receiver.close()
            XCTAssertTrue(receiver.isClosed)
        }

        // Case 3: Reliable ordered channel (both unset == -1 -> UInt16.max) MUST be accepted!
        do {
            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router)
            let (factory, pc, dc) = try makeChannel(maxRetransmits: -1, maxPacketLifeTime: -1)
            defer {
                receiver.close()
                dc.close(); pc.close(); withExtendedLifetime(factory) {}
            }
            XCTAssertEqual(dc.maxRetransmits, UInt16.max)
            XCTAssertEqual(dc.maxPacketLifeTime, UInt16.max)
            receiver.injectIncomingDataChannelForTesting(dc)
            await receiver.flushWorkQueueForTesting()
            XCTAssertFalse(receiver.isClosed, "Reliable ordered ctl channel with unset limits must be accepted")
        }
    }

    func testControlChannelClosingBeforeOpenClosesLinkImmediately() async throws {
        let fanOut = CaptureFanOut(initiallyActive: true)
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
        defer { sender.close() }

        XCTAssertFalse(sender.isControlChannelOpen)
        let closedExp = expectation(description: "closed when ctl closes before open")
        sender.onEvent = { event in
            if case .closed(.unavailable) = event {
                closedExp.fulfill()
            }
        }

        sender.injectDataChannelStateForTesting(.closed)
        await fulfillment(of: [closedExp], timeout: 10.0)
        sender.close()
        XCTAssertTrue(sender.isClosed)
    }

    // MARK: - Allowlisted public diagnostics and measured-media codec logging

    func testDiagnosticSummaryExcludesRawFmtpAllowlistsCodecAndDoesNotReportConfiguredAsMeasured() {
        let unmeasured = NegotiatedAudioCodec(
            mimeType: "audio/custom;secret=LEAK_MIME",
            payloadType: 111,
            clockRate: 48_000,
            channels: 1,
            sdpFmtpLine: "useinbandfec=1;x-raw-sdp=SECRET_FMTP_TOKEN",
            negotiatedPtimeMs: 20,
            targetBitrateBps: 32_000,
            measuredPacketTimeMs: nil,
            measuredBitrateBps: nil
        )
        XCTAssertFalse(unmeasured.hasMeasuredMedia)
        let summaryUnmeasured = unmeasured.diagnosticSummary
        XCTAssertFalse(summaryUnmeasured.contains("SECRET_FMTP_TOKEN"), "Raw sdpFmtpLine must never appear in public diagnosticSummary")
        XCTAssertFalse(summaryUnmeasured.contains("fmtp"), "fmtp field must not appear in public diagnosticSummary")
        XCTAssertFalse(summaryUnmeasured.contains("LEAK_MIME"), "Non-allowlisted codec strings must not appear in public diagnosticSummary")
        XCTAssertFalse(summaryUnmeasured.contains("20ms"), "Configured ptime must not be reported as measured")
        XCTAssertFalse(summaryUnmeasured.contains("32.0kbps"), "Target bitrate must not be reported as measured")
        XCTAssertTrue(summaryUnmeasured.contains("codec=audio/other"))
        XCTAssertTrue(summaryUnmeasured.contains("measuredPtime=unavailable"))
        XCTAssertTrue(summaryUnmeasured.contains("measuredBitrate=unavailable"))

        let measured = NegotiatedAudioCodec(
            mimeType: "audio/opus",
            payloadType: 111,
            clockRate: 48_000,
            channels: 2,
            sdpFmtpLine: "useinbandfec=1;x-raw-sdp=STILL_HIDDEN",
            negotiatedPtimeMs: 20,
            targetBitrateBps: 32_000,
            measuredPacketTimeMs: 20.1,
            measuredBitrateBps: 32_400
        )
        XCTAssertTrue(measured.hasMeasuredMedia)
        let summaryMeasured = measured.diagnosticSummary
        XCTAssertFalse(summaryMeasured.contains("STILL_HIDDEN"))
        XCTAssertFalse(summaryMeasured.contains("fmtp"))
        XCTAssertTrue(summaryMeasured.contains("codec=audio/opus"))
        XCTAssertTrue(summaryMeasured.contains("measuredPtime=20.1ms"))
        XCTAssertTrue(summaryMeasured.contains("measuredBitrate=32.4kbps"))
    }

    func testCodecLoggingWaitsUntilMeasuredMediaSamplesExist() throws {
        let fanOut = CaptureFanOut(initiallyActive: true)
        let logged = OSAllocatedUnfairLock<[NegotiatedAudioCodec]>(initialState: [])
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 500_000_000)
        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        config.onNegotiatedCodecLogged = { codec in
            logged.withLock { $0.append(codec) }
        }
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }
        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        let transport = TransportStatsSnapshot(
            dtlsState: "connected",
            iceState: "connected",
            srtpCipher: "AES_CM_128_HMAC_SHA1_80",
            tlsVersion: "FEFD",
            localCertificateFingerprint: sampleFP,
            remoteCertificateFingerprint: sampleFP,
            selectedPair: makeMatchingPair(state: "succeeded"),
            bytesSent: 100,
            bytesReceived: 100
        )

        // 1. First connected snapshot has NO measured ptime/bitrate yet -> must NOT log or suppress future logging!
        let earlyCodec = NegotiatedAudioCodec(
            mimeType: "audio/opus",
            payloadType: 111,
            clockRate: 48_000,
            channels: 2,
            sdpFmtpLine: "useinbandfec=1",
            negotiatedPtimeMs: 20,
            targetBitrateBps: 32_000,
            measuredPacketTimeMs: nil,
            measuredBitrateBps: nil
        )
        let earlySnap = RTCStatisticsSnapshot(
            timestampUs: 1_000_000,
            inboundAudio: nil,
            outboundAudio: nil,
            negotiatedCodec: earlyCodec,
            transport: transport,
            roundTripTimeMs: 2.0,
            jitterMs: nil,
            remotePacketsLost: nil,
            remoteFractionLost: nil
        )
        sender.processStatisticsSnapshotForTesting(earlySnap)
        XCTAssertTrue(logged.withLock { $0.isEmpty }, "Unmeasured initial snapshot must not log or suppress measured codec logging")

        // 2. Subsequent snapshot with measured media values -> logs once!
        let measuredCodec = NegotiatedAudioCodec(
            mimeType: "audio/opus",
            payloadType: 111,
            clockRate: 48_000,
            channels: 2,
            sdpFmtpLine: "useinbandfec=1",
            negotiatedPtimeMs: 20,
            targetBitrateBps: 32_000,
            measuredPacketTimeMs: 20.0,
            measuredBitrateBps: 32_600
        )
        let measuredSnap = RTCStatisticsSnapshot(
            timestampUs: 2_000_000,
            inboundAudio: nil,
            outboundAudio: nil,
            negotiatedCodec: measuredCodec,
            transport: transport,
            roundTripTimeMs: 2.0,
            jitterMs: nil,
            remotePacketsLost: nil,
            remoteFractionLost: nil
        )
        sender.processStatisticsSnapshotForTesting(measuredSnap)
        XCTAssertEqual(logged.withLock { $0.count }, 1)
        XCTAssertEqual(logged.withLock { $0.first }, measuredCodec)

        // 3. Further snapshots do not duplicate log.
        sender.processStatisticsSnapshotForTesting(measuredSnap)
        XCTAssertEqual(logged.withLock { $0.count }, 1)
    }

    // MARK: - Role-Specific Sender & Receiver Selected-Pair Rules

    func testSenderStrictlyRequiresHostToHostWithExactAddressesAndPortsNeverPrflxOrRedacted() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 800, count: 480)

        func makeArmedSender(fanOut: CaptureFanOut) throws -> RTCLink {
            let config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: true)
            )
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
            XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
            XCTAssertTrue(sender.captureAdapter?.startRecording() == true)
            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil,
                expectedLocalPorts: [51_000],
                expectedRemotePorts: [52_000]
            )
            return sender
        }

        // Case 1: Sender MUST reject remote `prflx` even when IP and port match boundary exactly!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let sender = try makeArmedSender(fanOut: fanOut)
            defer { sender.close() }
            let prflxMatchingIP = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: prflxMatchingIP))
            XCTAssertTrue(sender.isClosed, "Sender must never accept remote prflx even with matching address and port")
            XCTAssertFalse(sender.isAudioGateOpen)
            XCTAssertEqual(sender.boundaryViolationCount, 1)
            samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 1) }
            XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 0)
        }

        // Case 2: Sender MUST reject remote `prflx` with redacted address ("" and "redacted-ip.invalid")!
        for redacted in ["", "redacted-ip.invalid"] {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let sender = try makeArmedSender(fanOut: fanOut)
            defer { sender.close() }
            let pair = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: redacted, remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: pair))
            XCTAssertTrue(sender.isClosed, "Sender must reject redacted prflx address '\(redacted)'")
            XCTAssertEqual(sender.boundaryViolationCount, 1)
            XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 0)
        }

        // Case 3: Sender MUST reject remote `host` with redacted address!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let sender = try makeArmedSender(fanOut: fanOut)
            defer { sender.close() }
            let pair = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "redacted-ip.invalid", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "host", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: pair))
            XCTAssertTrue(sender.isClosed, "Sender must reject redacted remote host address")
            XCTAssertEqual(sender.boundaryViolationCount, 1)
        }

        // Case 4: Sender MUST reject delegate callback reporting remote `prflx` or redacted address immediately!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let sender = try makeArmedSender(fanOut: fanOut)
            defer { sender.close() }
            sender.injectSelectedPairForTesting(
                localSDP: "candidate:1 1 udp 2122260223 \(sampleBoundary.localAddress) 51000 typ host",
                remoteSDP: "candidate:2 1 udp 1853628159 redacted-ip.invalid 52000 typ prflx"
            )
            let exp = expectation(description: "workQueue drained")
            Task {
                await sender.flushWorkQueueForTesting()
                exp.fulfill()
            }
            wait(for: [exp], timeout: 10.0)
            XCTAssertTrue(sender.isClosed, "Sender delegate must close immediately on remote prflx/redacted candidate")
            XCTAssertEqual(sender.boundaryViolationCount, 1)
        }

        // Case 5: Sender MUST reject wrong local port (Offer port mismatch) and wrong remote port (Answer port mismatch)!
        for (lPort, rPort, label) in [(UInt16(51_001), UInt16(52_000), "wrong local port"), (UInt16(51_000), UInt16(52_001), "wrong remote port")] {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let sender = try makeArmedSender(fanOut: fanOut)
            defer { sender.close() }
            let pair = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: lPort, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: sampleBoundary.remoteAddress, remotePort: rPort, remoteProtocol: "udp",
                remoteCandidateType: "host", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: pair))
            XCTAssertTrue(sender.isClosed, "Sender must reject \(label)")
            XCTAssertEqual(sender.boundaryViolationCount, 1)
        }

        // Case 6: Sender MUST reject local `prflx`!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let sender = try makeArmedSender(fanOut: fanOut)
            defer { sender.close() }
            let pair = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "prflx", localNetworkType: "vpn",
                remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "host", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: pair))
            XCTAssertTrue(sender.isClosed, "Sender must reject non-host local candidate")
            XCTAssertEqual(sender.boundaryViolationCount, 1)
        }

        // Case 7: Sender ACCEPTS exact host<->host with matching addresses, ports, DTLS, and fingerprint!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let sender = try makeArmedSender(fanOut: fanOut)
            defer { sender.close() }
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertFalse(sender.isClosed)
            XCTAssertTrue(sender.isBoundaryVerified)
            XCTAssertTrue(sender.isAudioGateOpen)
        }
    }

    func testReceiverAcceptsRedactedOrExactPrflxAndExactHostAndClosesOnEverythingElse() throws {
        let router = PlayoutRouter()

        func makeReceiverLink(interfaceValid: Bool = true) throws -> RTCLink {
            let config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: interfaceValid)
            )
            let rx = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router, configuration: config)
            rx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil,
                expectedLocalPorts: [51_000],
                expectedRemotePorts: [52_000]
            )
            return rx
        }

        // Positive 1: local host/udp on Answer port + remote prflx/udp on Offer port with redacted address ("", "redacted-ip.invalid") -> ACCEPTED!
        for redacted in ["", "redacted-ip.invalid"] {
            let rx = try makeReceiverLink()
            defer { rx.close() }
            let pair = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: redacted, remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: pair))
            XCTAssertFalse(rx.isClosed)
            XCTAssertTrue(rx.isBoundaryVerified, "Receiver must accept redacted prflx ('\(redacted)') on exact Offer port")
        }

        // Positive 2: remote prflx/udp with present address == authenticated remote IP + exact Offer port -> ACCEPTED!
        do {
            let rx = try makeReceiverLink()
            defer { rx.close() }
            let pair = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: pair))
            XCTAssertFalse(rx.isClosed)
            XCTAssertTrue(rx.isBoundaryVerified)
        }

        // Positive 3: remote host/udp with exact authenticated address and exact Offer port -> ACCEPTED!
        do {
            let rx = try makeReceiverLink()
            defer { rx.close() }
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertFalse(rx.isClosed)
            XCTAssertTrue(rx.isBoundaryVerified)
        }

        // Negative cases: ALL must close immediately with boundaryViolation!
        let badPairs: [(String, SelectedCandidatePairSnapshot)] = [
            ("prflx wrong port", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "", remotePort: 52_001, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("prflx wrong local Answer port", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_001, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("prflx present foreign IP", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "100.64.30.1", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("prflx non-redacted hostname", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "foo.local", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("remote host with redacted address", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "host", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("remote host with wrong IP", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "100.64.30.1", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "host", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("remote host with wrong port", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_999, remoteProtocol: "udp",
                remoteCandidateType: "host", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("remote srflx rejected", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "srflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("remote relay rejected", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "relay", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("local prflx rejected", SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "prflx", localNetworkType: "vpn",
                remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
            ("local en0 address rejected", SelectedCandidatePairSnapshot(
                localAddress: "192.0.2.16", localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "unknown",
                remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )),
        ]

        for (label, badPair) in badPairs {
            let rx = try makeReceiverLink()
            defer { rx.close() }
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: badPair))
            XCTAssertTrue(rx.isClosed, "Receiver must close immediately for: \(label)")
            XCTAssertFalse(rx.isBoundaryVerified, "Receiver must not verify for: \(label)")
            XCTAssertEqual(rx.boundaryViolationCount, 1, "Expected 1 boundaryViolation for: \(label)")
        }

        // Negative: wrong remote DTLS certificate SHA-256 fingerprint closes immediately!
        do {
            let rx = try makeReceiverLink()
            defer { rx.close() }
            let wrongFP = "FF:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"
            let goodPrflx = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: goodPrflx, remoteFP: wrongFP))
            XCTAssertTrue(rx.isClosed, "Wrong remote DTLS certificate fingerprint must close immediately")
            XCTAssertFalse(rx.isBoundaryVerified)
            XCTAssertEqual(rx.boundaryViolationCount, 1)
        }

        // Negative: failed interface index check closes immediately!
        do {
            let rx = try makeReceiverLink(interfaceValid: false)
            defer { rx.close() }
            let goodPrflx = SelectedCandidatePairSnapshot(
                localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                localCandidateType: "host", localNetworkType: "vpn",
                remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
                remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
            )
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: goodPrflx))
            XCTAssertTrue(rx.isClosed, "Invalid interface index must close immediately")
            XCTAssertFalse(rx.isBoundaryVerified)
            XCTAssertEqual(rx.boundaryViolationCount, 1)
        }
    }

    // MARK: - Monotonic freshness without wall-clock time (both clock-jump directions)

    func testMonotonicFreshnessDiscardsOutstandingCollectionsWaitsCacheLifetimeAndIgnoresSystemClockJumps() async throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let cacheLifetimeNs: UInt64 = 60_000_000 // 60 ms
        let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000) // 10 s
        let wallUs = OSAllocatedUnfairLock<Double>(initialState: 1_700_000_000_000_000) // wall clock

        let pair = makeMatchingPair(state: "succeeded")
        let fp = sampleFP
        let statsGateEnter = DispatchSemaphore(value: 0)
        let statsGateRelease = DispatchSemaphore(value: 0)
        let holdNextStatsQuery = RTAtomicInt32(0)

        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { monoNs.withLock { $0 } }
        config.statsCacheLifetimeNs = cacheLifetimeNs
        config.testingFreshnessRetryDelayMs = 5
        config.testingStatsProvider = {
            if holdNextStatsQuery.compareExchange(expected: 1, desired: 0) {
                statsGateEnter.signal()
                _ = statsGateRelease.wait(timeout: .now() + .seconds(10))
            }
            let ts = wallUs.withLock { $0 }
            return RTCStatisticsSnapshot(
                timestampUs: ts,
                inboundAudio: nil,
                outboundAudio: nil,
                negotiatedCodec: nil,
                transport: TransportStatsSnapshot(
                    dtlsState: "connected",
                    iceState: "connected",
                    srtpCipher: "AES_CM_128_HMAC_SHA1_80",
                    tlsVersion: "FEFD",
                    localCertificateFingerprint: fp,
                    remoteCertificateFingerprint: fp,
                    selectedPair: pair,
                    bytesSent: 100,
                    bytesReceived: 100
                ),
                roundTripTimeMs: 2.0,
                jitterMs: nil,
                remotePacketsLost: nil,
                remoteFractionLost: nil
            )
        }

        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)
        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // 1. Initial verification succeeds.
        sender.evaluateBoundarySnapshotSyncForTesting(
            makeSnapshot(timestampUs: wallUs.withLock { $0 }, iceState: "connected", selectedPair: pair)
        )
        XCTAssertTrue(sender.isBoundaryVerified)
        XCTAssertTrue(sender.isAudioGateOpen)

        // 2. Outstanding collection started BEFORE revocation MUST be discarded when revocation bumps epoch,
        //    EVEN IF the system wall clock jumps FORWARD by +1 hour!
        holdNextStatsQuery.store(1)
        sender.triggerPeriodicStatsPollForTesting()
        let enteredOutstanding = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                cont.resume(returning: statsGateEnter.wait(timeout: .now() + .seconds(10)) == .success)
            }
        }
        XCTAssertTrue(enteredOutstanding, "Expected outstanding stats collection to be in flight")

        let revokeTimeNs = monoNs.withLock { $0 += 20_000_000; return $0 }
        let expectedDeadlineNs = revokeTimeNs + cacheLifetimeNs
        // Jump system wall clock FORWARD by +1 hour!
        wallUs.withLock { $0 += 3_600_000_000 }
        sender.recheckBoundary()
        XCTAssertFalse(sender.isAudioGateOpen)
        XCTAssertEqual(sender.authorization.freshnessDeadlineNs, expectedDeadlineNs)
        let revokedEpoch = sender.authorization.currentEpoch

        // Release the outstanding pre-revocation collection: MUST be discarded by monotonic epoch!
        statsGateRelease.signal()
        let discardDeadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        while DispatchTime.now().uptimeNanoseconds < discardDeadline {
            await sender.flushWorkQueueForTesting()
            if sender.staleEpochDiscardCountForTesting >= 1 { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThanOrEqual(sender.staleEpochDiscardCountForTesting, 1, "Outstanding collection across revocation must be discarded")
        XCTAssertFalse(sender.isBoundaryVerified, "Discarded outstanding collection must not verify")
        XCTAssertFalse(sender.isAudioGateOpen)

        // 3. While monotonic clock is BEFORE cache lifetime expiry (T_rev + L - 1 and exact tie T_rev + L),
        //    EVEN WITH system wall clock jumped +1 hour FORWARD, collections MUST be rejected!
        for offsetNs: UInt64 in [0, cacheLifetimeNs / 2, cacheLifetimeNs - 1, cacheLifetimeNs] {
            monoNs.withLock { $0 = revokeTimeNs + offsetNs }
            wallUs.withLock { $0 += 3_600_000_000 } // huge forward wall-clock jump!
            let token = sender.authorization.beginStatisticsCollection()
            XCTAssertFalse(token.isEligibleForFreshness, "Offset \(offsetNs) ns must not be eligible yet")
            sender.evaluateBoundarySnapshotSyncForTesting(
                makeSnapshot(timestampUs: wallUs.withLock { $0 }, iceState: "connected", selectedPair: pair),
                collection: token
            )
            XCTAssertFalse(sender.isBoundaryVerified, "Pre-cache-expiry collection at offset \(offsetNs) ns must be rejected despite forward wall-clock jump")
            XCTAssertFalse(sender.isAudioGateOpen)
        }
        XCTAssertGreaterThanOrEqual(sender.staleCacheRejectCountForTesting, 4)

        let samples = [Int16](repeating: 333, count: 480)
        let beforeDeliver = sender.captureAdapter?.deliveredCallbacks ?? -1
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 1) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, beforeDeliver, "Zero audio may pass while waiting out monotonic cache lifetime")

        // 4. Advance monotonic clock strictly past cache lifetime (T_rev + L + 1), AND jump system wall clock
        //    BACKWARD by -24 hours (so report timestampUs is far in the past!).
        //    Freshness MUST SUCCEED automatically via monotonic retry without waiting for wall clock!
        wallUs.withLock { $0 -= 86_400_000_000 } // -24 hours backward system clock jump!
        monoNs.withLock { $0 = expectedDeadlineNs + 1 }

        let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if sender.isBoundaryVerified && sender.isAudioGateOpen { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(sender.authorization.currentEpoch, revokedEpoch)
        XCTAssertTrue(sender.isBoundaryVerified, "Collection requested after monotonic cache lifetime must succeed even after -24h backward system clock jump")
        XCTAssertTrue(sender.isAudioGateOpen)

        // 5. Repeat with another revocation + extreme backward wall-clock jump (wall clock to 0 / negative)
        //    followed by monotonic advancement -> still rejected before deadline and accepted right after!
        let rev2Ns = monoNs.withLock { $0 += 10_000_000; return $0 }
        _ = sender.authorization.revoke()
        wallUs.withLock { $0 = 1_000 } // tiny historical wall clock!
        monoNs.withLock { $0 = rev2Ns + cacheLifetimeNs }
        sender.evaluateBoundarySnapshotSyncForTesting(
            makeSnapshot(timestampUs: 1_000, iceState: "connected", selectedPair: pair)
        )
        XCTAssertFalse(sender.isBoundaryVerified)

        monoNs.withLock { $0 = rev2Ns + cacheLifetimeNs + 1 }
        sender.evaluateBoundarySnapshotSyncForTesting(
            makeSnapshot(timestampUs: 1_000, iceState: "connected", selectedPair: pair)
        )
        XCTAssertTrue(sender.isBoundaryVerified, "Backward wall-clock jump must never block monotonic post-cache-lifetime verification")
        XCTAssertTrue(sender.isAudioGateOpen)
    }

    func testDelegateICEReadinessStaysIndependentOfStatistics() async throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 20_000_000_000)
        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)

        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // Delegate drops ICE to .disconnected.
        clockNs.withLock { $0 += 10_000_000 }
        sender.injectIceConnectionStateForTesting(.disconnected)
        await sender.flushWorkQueueForTesting()
        XCTAssertFalse(sender.isICEConnectedForTesting)

        // Even a BRAND-NEW fresh stats report (after cache lifetime) claiming iceState="connected" MUST NOT
        // overwrite delegate ICE readiness or reopen authorization!
        clockNs.withLock { $0 += 100_000_000 }
        let freshStatsClaimingConnected = makeSnapshot(
            timestampUs: 20_020_000,
            dtlsState: "connected",
            iceState: "connected",
            selectedPair: makeMatchingPair(state: "succeeded")
        )
        sender.evaluateBoundarySnapshotSyncForTesting(freshStatsClaimingConnected)
        XCTAssertFalse(sender.isICEConnectedForTesting, "Statistics must never overwrite delegate ICE readiness")
        XCTAssertFalse(sender.isBoundaryVerified)
        XCTAssertFalse(sender.isAudioGateOpen)

        // Only once the ICE delegate ITSELF reports .connected AND a fresh post-cache-lifetime collection arrives does authorization open!
        sender.injectIceConnectionStateForTesting(.connected)
        await sender.flushWorkQueueForTesting()
        clockNs.withLock { $0 += 100_000_000 }
        let freshAfterDelegateConnected = makeSnapshot(
            timestampUs: 20_040_000,
            dtlsState: "connected",
            iceState: "connected",
            selectedPair: makeMatchingPair(state: "succeeded")
        )
        sender.evaluateBoundarySnapshotSyncForTesting(freshAfterDelegateConnected)
        XCTAssertTrue(sender.isICEConnectedForTesting)
        XCTAssertTrue(sender.isBoundaryVerified)
        XCTAssertTrue(sender.isAudioGateOpen)
    }

    // MARK: - Unified stats path (public & periodic); mismatch closes before packets

    func testPublicFetchStatisticsClosesOnForeignPairWithoutPublishingPacketProgress() async throws {
        let router = PlayoutRouter()
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 30_000_000_000)
        let foreignPair = SelectedCandidatePairSnapshot(
            localAddress: "192.0.2.16", localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "unknown",
            remoteAddress: "100.64.30.1", remotePort: 52_000, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 5.0
        )
        let foreignSnap = makeSnapshot(
            timestampUs: 30_010_000,
            dtlsState: "connected",
            iceState: "connected",
            selectedPair: foreignPair,
            inboundPacketsReceived: 42
        )

        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        config.testingStatsProvider = { foreignSnap }

        let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router, configuration: config)
        defer { receiver.close() }

        let events = OSAllocatedUnfairLock<[LinkEvent]>(initialState: [])
        let closedExp = expectation(description: "closed on foreign pair via public fetchStatistics")
        receiver.onEvent = { ev in
            events.withLock { $0.append(ev) }
            if case .closed(.boundaryViolation) = ev {
                closedExp.fulfill()
            }
        }

        receiver.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        let returned = await receiver.fetchStatistics()
        XCTAssertNil(returned, "Public fetchStatistics must close the link on foreign pair and return nil")
        XCTAssertTrue(receiver.isClosed, "Public fetchStatistics must close link immediately on foreign pair")
        XCTAssertFalse(receiver.isBoundaryVerified)
        XCTAssertFalse(receiver.isAudioGateOpen)
        XCTAssertEqual(receiver.boundaryViolationCount, 1)
        XCTAssertEqual(receiver.receivedAudioPackets, 0, "Packet progress must NOT be published when boundary check fails")

        await fulfillment(of: [closedExp], timeout: 10.0)
        let packetEvents = events.withLock { list in
            list.filter { if case .packets = $0 { return true }; return false }
        }
        XCTAssertTrue(packetEvents.isEmpty, "Zero .packets events may be emitted on mismatching stats snapshot")
    }

    func testPeriodicStatsChecksBoundaryBeforePublishingPacketsAndDiscardsStaleReports() async throws {
        let router = PlayoutRouter()
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 40_000_000_000)

        let goodPrflx = SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "vpn",
            remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 3.0
        )
        let wrongPortPrflx = SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "vpn",
            remoteAddress: "", remotePort: 52_999, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 3.0
        )

        let nextSnap = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        config.testingStatsProvider = { nextSnap.withLock { $0 } }

        let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router, configuration: config)
        defer { receiver.close() }

        let emittedPackets = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let closedExp = expectation(description: "closed on periodic mismatch")
        receiver.onEvent = { ev in
            if case .packets(let n) = ev {
                emittedPackets.withLock { $0.append(n) }
            }
            if case .closed(.boundaryViolation) = ev {
                closedExp.fulfill()
            }
        }

        receiver.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // 1. Legitimate fresh periodic poll verifies boundary FIRST and then publishes packets = 10.
        let snap10 = makeSnapshot(timestampUs: 40_005_000, selectedPair: goodPrflx, inboundPacketsReceived: 10)
        nextSnap.withLock { $0 = snap10 }
        receiver.triggerPeriodicStatsPollForTesting()
        let okDeadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        while DispatchTime.now().uptimeNanoseconds < okDeadline && receiver.receivedAudioPackets < 10 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(receiver.isBoundaryVerified)
        XCTAssertEqual(receiver.receivedAudioPackets, 10)

        // 2. Revoke at T_rev, then attempt a periodic poll BEFORE cache lifetime has passed (with packets=50):
        //    MUST be rejected — ZERO packet progress published!
        clockNs.withLock { $0 += 20_000_000 }
        _ = receiver.authorization.revoke()
        let snap50Stale = makeSnapshot(timestampUs: 99_999_999, selectedPair: goodPrflx, inboundPacketsReceived: 50)
        nextSnap.withLock { $0 = snap50Stale }
        receiver.triggerPeriodicStatsPollForTesting()
        try? await Task.sleep(nanoseconds: 30_000_000)
        await receiver.flushWorkQueueForTesting()
        XCTAssertEqual(receiver.receivedAudioPackets, 10, "Pre-cache-expiry periodic poll must not publish packet progress")
        XCTAssertFalse(receiver.isBoundaryVerified)

        // 3. Advance monotonic clock past cache lifetime and poll with WRONG PORT and packets=99:
        //    MUST revoke & close immediately BEFORE publishing packets=99!
        clockNs.withLock { $0 += 100_000_000 }
        let snap99Wrong = makeSnapshot(timestampUs: 40_030_000, selectedPair: wrongPortPrflx, inboundPacketsReceived: 99)
        nextSnap.withLock { $0 = snap99Wrong }
        receiver.triggerPeriodicStatsPollForTesting()
        await fulfillment(of: [closedExp], timeout: 10.0)
        receiver.close()
        XCTAssertTrue(receiver.isClosed)
        XCTAssertEqual(receiver.boundaryViolationCount, 1)
        XCTAssertEqual(receiver.receivedAudioPackets, 10, "Periodic stats must NOT advance rx packets on boundary mismatch")
        XCTAssertFalse(emittedPackets.withLock { $0.contains(99) || $0.contains(50) })
    }

    func testFetchStatisticsReturnsNilWheneverHandlerRejectsSnapshot() async throws {
        let router = PlayoutRouter()
        let cacheLifetimeNs: UInt64 = 60_000_000
        let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 45_000_000_000)

        let goodPrflx = SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "vpn",
            remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 3.0
        )

        let currentSnap = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
        let holdProvider = RTAtomicInt32(0)
        let enteredProvider = DispatchSemaphore(value: 0)
        let releaseProvider = DispatchSemaphore(value: 0)

        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { monoNs.withLock { $0 } }
        config.statsCacheLifetimeNs = cacheLifetimeNs
        config.testingStatsProvider = {
            if holdProvider.compareExchange(expected: 1, desired: 0) {
                enteredProvider.signal()
                _ = releaseProvider.wait(timeout: .now() + .seconds(10))
            }
            return currentSnap.withLock { $0 }
        }

        let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router, configuration: config)
        defer { receiver.close() }
        receiver.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // 1. Valid snapshot when eligible -> accepted and returned!
        let snap12 = makeSnapshot(timestampUs: 1_700_000_000_000_000, selectedPair: goodPrflx, inboundPacketsReceived: 12)
        currentSnap.withLock { $0 = snap12 }
        let ok1 = await receiver.fetchStatistics()
        XCTAssertEqual(ok1?.inboundAudio?.packetsReceived, 12)
        XCTAssertTrue(receiver.isBoundaryVerified)
        XCTAssertEqual(receiver.receivedAudioPackets, 12)

        // 2. Rejected due to pre-cache-expiry after revocation -> MUST return nil!
        let revNs = monoNs.withLock { $0 += 10_000_000; return $0 }
        _ = receiver.authorization.revoke()
        let cachedSnap30 = makeSnapshot(timestampUs: 1_700_000_999_000_000, selectedPair: goodPrflx, inboundPacketsReceived: 30)
        currentSnap.withLock { $0 = cachedSnap30 }
        monoNs.withLock { $0 = revNs + cacheLifetimeNs } // exact boundary, NOT strictly past cache lifetime!
        let preExpiryRes = await receiver.fetchStatistics()
        XCTAssertNil(preExpiryRes, "fetchStatistics() must return nil when monotonic cache lifetime has not yet passed")
        XCTAssertEqual(receiver.receivedAudioPackets, 12, "Rejected pre-cache-expiry fetch must not publish packets")

        // 3. Rejected due to outstanding collection invalidated by revocation mid-flight -> MUST return nil!
        monoNs.withLock { $0 = revNs + cacheLifetimeNs + 1 }
        holdProvider.store(1)
        let outstandingSnap40 = makeSnapshot(timestampUs: 1_700_000_999_000_000, selectedPair: goodPrflx, inboundPacketsReceived: 40)
        currentSnap.withLock { $0 = outstandingSnap40 }
        let inFlightTask = Task { await receiver.fetchStatistics() }
        let entered = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                cont.resume(returning: enteredProvider.wait(timeout: .now() + .seconds(10)) == .success)
            }
        }
        XCTAssertTrue(entered)
        monoNs.withLock { $0 += 5_000_000 }
        _ = receiver.authorization.revoke() // invalidates outstanding fetchStatistics() epoch!
        releaseProvider.signal()
        let outstandingRes = await inFlightTask.value
        XCTAssertNil(outstandingRes, "fetchStatistics() must return nil when revocation invalidates an outstanding collection")
        XCTAssertEqual(receiver.receivedAudioPackets, 12)

        // 4. Rejected due to unverified / incomplete evidence (delegate ICE disconnected) -> MUST return nil!
        receiver.injectIceConnectionStateForTesting(.disconnected)
        await receiver.flushWorkQueueForTesting()
        monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
        let unverifiedSnap50 = makeSnapshot(timestampUs: 1_700_000_000_000_000, selectedPair: goodPrflx, inboundPacketsReceived: 50)
        currentSnap.withLock { $0 = unverifiedSnap50 }
        let unverifiedRes = await receiver.fetchStatistics()
        XCTAssertNil(unverifiedRes, "fetchStatistics() must return nil when handler rejects snapshot due to incomplete/unverified evidence")
        XCTAssertEqual(receiver.receivedAudioPackets, 12)

        // 5. Restore delegate ICE + advance monotonic clock past cache lifetime -> returns accepted snapshot!
        receiver.injectIceConnectionStateForTesting(.connected)
        await receiver.flushWorkQueueForTesting()
        monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
        let freshSnap60 = makeSnapshot(timestampUs: 1_700_000_000_000_000, selectedPair: goodPrflx, inboundPacketsReceived: 60)
        currentSnap.withLock { $0 = freshSnap60 }
        let ok2 = await receiver.fetchStatistics()
        XCTAssertEqual(ok2?.inboundAudio?.packetsReceived, 60)
        XCTAssertTrue(receiver.isBoundaryVerified)
        XCTAssertEqual(receiver.receivedAudioPackets, 60)
    }

    // MARK: - External gate intent is its own monotonic sequence on RTCLink

    func testStaleExternalGateOpenAfterNewerCloseChangesNothingAndLegitimateReopenRecovers() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 50_000_000_000)

        var config = RTCLinkConfiguration(
            requireExplicitGate: true,
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }
        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        let fakeADM = FakeADMDelegate(); fakeADM.device = sender.captureAdapter
        XCTAssertTrue(sender.captureAdapter?.initialize(with: fakeADM) == true)
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)
        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // Suspend older setGate(true) (seq=1) right after sequence allocation and BEFORE workQueue applies it.
        let enteredOpen = DispatchSemaphore(value: 0)
        let releaseStaleOpen = DispatchSemaphore(value: 0)
        sender.authorization.testingHookBeforeApplyExternalGate = { seq, open in
            if open && seq == 1 {
                enteredOpen.signal()
                releaseStaleOpen.wait()
            }
        }

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            sender.setGate(true) // seq=1
            group.leave()
        }
        XCTAssertEqual(enteredOpen.wait(timeout: .now() + .seconds(10)), .success)

        // Newer setGate(false) (seq=2) runs and completes while seq=1 is suspended!
        clockNs.withLock { $0 += 10_000_000 }
        sender.setGate(false)
        XCTAssertFalse(sender.authorization.isExternalGateEnabled)
        XCTAssertEqual(sender.authorization.appliedExternalGateSequence, 2)

        // Resume stale seq=1 setGate(true): MUST change NOTHING!
        releaseStaleOpen.signal()
        XCTAssertEqual(group.wait(timeout: .now() + .seconds(10)), .success)
        sender.authorization.testingHookBeforeApplyExternalGate = nil

        XCTAssertFalse(sender.authorization.isExternalGateEnabled, "Stale setGate(true) must not mutate externalGateEnabled")
        XCTAssertEqual(sender.authorization.appliedExternalGateSequence, 2)

        // Next fresh verification succeeds after monotonic cache lifetime: verified == true, BUT audio MUST stay CLOSED!
        clockNs.withLock { $0 += 100_000_000 }
        let freshSnap1 = makeSnapshot(timestampUs: 50_020_000, selectedPair: makeMatchingPair())
        sender.evaluateBoundarySnapshotSyncForTesting(freshSnap1)
        XCTAssertTrue(sender.isBoundaryVerified)
        XCTAssertFalse(sender.isAudioGateOpen, "Next verification must NOT reopen capture against closed external gate")

        let samples = [Int16](repeating: 500, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 1) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 0)

        // Now a legitimate newer setGate(true) (seq=3) opens capture, and audio flows immediately!
        sender.setGate(true)
        XCTAssertTrue(sender.authorization.isExternalGateEnabled)
        XCTAssertEqual(sender.authorization.appliedExternalGateSequence, 3)
        XCTAssertTrue(sender.isAudioGateOpen, "Legitimate newer setGate(true) after verification must open capture")
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 2) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 1)

        // Close again, then legitimate setGate(true) + fresh verification -> capture MUST come back (lease not permanently dead)!
        clockNs.withLock { $0 += 10_000_000 }
        sender.setGate(false)
        XCTAssertFalse(sender.isAudioGateOpen)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 3) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 1)

        sender.setGate(true)
        clockNs.withLock { $0 += 100_000_000 }
        let freshSnap2 = makeSnapshot(timestampUs: 50_040_000, selectedPair: makeMatchingPair())
        sender.evaluateBoundarySnapshotSyncForTesting(freshSnap2)
        XCTAssertTrue(sender.isAudioGateOpen)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 4) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 2, "Capture must come back after close -> reopen -> fresh verification")
    }

    func testCloseAtomicallySetsIntentAndKillsPendingOpenBeforeCloseReachesWorkQueue() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 55_000_000_000)

        var config = RTCLinkConfiguration(
            requireExplicitGate: true,
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { monoNs.withLock { $0 } }
        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        defer { sender.close() }

        let fakeADM = FakeADMDelegate(); fakeADM.device = sender.captureAdapter
        XCTAssertTrue(sender.captureAdapter?.initialize(with: fakeADM) == true)
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)
        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // Subcase A: Close sets intent=false synchronously BEFORE reaching workQueue ->
        // fresh stats processed in that interval MUST NOT reopen audio!
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
        sender.setGate(true) // seq 1
        XCTAssertTrue(sender.isAudioGateOpen)

        let closeSuspended = DispatchSemaphore(value: 0)
        let releaseClose = DispatchSemaphore(value: 0)
        sender.authorization.testingHookBeforeApplyExternalGate = { seq, open in
            if !open && seq == 2 {
                closeSuspended.signal()
                _ = releaseClose.wait(timeout: .now() + .seconds(10))
            }
        }
        let closeGroup = DispatchGroup()
        closeGroup.enter()
        DispatchQueue.global().async {
            sender.setGate(false) // seq 2: sets intent=false, seq=2, word=closed in ONE critical section, then suspends before workQueue!
            closeGroup.leave()
        }
        XCTAssertEqual(closeSuspended.wait(timeout: .now() + .seconds(10)), .success)

        // While close (seq 2) has NOT reached workQueue yet:
        // intent MUST already be false, word MUST already be closed, and fresh post-cache-expiry stats MUST NOT reopen audio!
        XCTAssertFalse(sender.authorization.isExternalGateEnabled, "Close must set externalGateEnabled = false atomically in Phase 1 critical section")
        XCTAssertFalse(sender.isAudioGateOpen)
        monoNs.withLock { $0 += 100_000_000 }
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
        XCTAssertTrue(sender.isBoundaryVerified)
        XCTAssertFalse(sender.isAudioGateOpen, "Fresh stats arriving before close reaches workQueue MUST NOT reopen audio")

        let samples = [Int16](repeating: 612, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 1) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 0)

        releaseClose.signal()
        XCTAssertEqual(closeGroup.wait(timeout: .now() + .seconds(10)), .success)
        sender.authorization.testingHookBeforeApplyExternalGate = nil

        // Subcase B: Pending open (seq 3) issued BEFORE close (seq 4) reaches workQueue FIRST while close (seq 4)
        // is STILL suspended before workQueue -> pending open (seq 3) MUST BE DEAD!
        let open3Suspended = DispatchSemaphore(value: 0)
        let releaseOpen3 = DispatchSemaphore(value: 0)
        let close4Suspended = DispatchSemaphore(value: 0)
        let releaseClose4 = DispatchSemaphore(value: 0)

        sender.authorization.testingHookBeforeApplyExternalGate = { seq, open in
            if open && seq == 3 {
                open3Suspended.signal()
                _ = releaseOpen3.wait(timeout: .now() + .seconds(10))
            } else if !open && seq == 4 {
                close4Suspended.signal()
                _ = releaseClose4.wait(timeout: .now() + .seconds(10))
            }
        }

        let open3Group = DispatchGroup()
        let close4Group = DispatchGroup()
        open3Group.enter()
        DispatchQueue.global().async {
            sender.setGate(true) // seq 3 (pending open)
            open3Group.leave()
        }
        XCTAssertEqual(open3Suspended.wait(timeout: .now() + .seconds(10)), .success)

        close4Group.enter()
        DispatchQueue.global().async {
            sender.setGate(false) // seq 4 (close, ALSO suspended before workQueue!)
            close4Group.leave()
        }
        XCTAssertEqual(close4Suspended.wait(timeout: .now() + .seconds(10)), .success)

        // Resume OLDER open (seq 3) FIRST and wait for it to finish on workQueue while close (seq 4) has NOT reached workQueue yet!
        releaseOpen3.signal()
        XCTAssertEqual(open3Group.wait(timeout: .now() + .seconds(10)), .success)

        monoNs.withLock { $0 += 100_000_000 }
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))

        XCTAssertFalse(sender.authorization.isExternalGateEnabled, "Pending open before close MUST be dead even if it reaches workQueue before close")
        XCTAssertFalse(sender.isAudioGateOpen)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 2) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 0)

        releaseClose4.signal()
        XCTAssertEqual(close4Group.wait(timeout: .now() + .seconds(10)), .success)
        sender.authorization.testingHookBeforeApplyExternalGate = nil

        // Legitimate newer open (seq 5) after close brings audio right back!
        sender.setGate(true)
        XCTAssertTrue(sender.authorization.isExternalGateEnabled)
        XCTAssertTrue(sender.isAudioGateOpen)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 3) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, 1)
    }

    // MARK: - Receiver link early route & mid-call revocation zero device output

    func testReceiverLinkEarlyRouteAndBoundaryLossImmediatelyZeroDeviceOutput() throws {
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 60_000_000_000)
        let router = PlayoutRouter()

        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }

        let receiver = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(boundary: sampleBoundary, playoutRouter: router, configuration: config)
        defer { receiver.close() }
        guard let playAdapter = receiver.playoutAdapter else {
            XCTFail("Expected receiver playoutAdapter")
            return
        }

        // Attach a FakeADMDelegate producing non-zero 1234 samples so we can directly pull device output!
        let fakeADM = FakeADMDelegate(); fakeADM.device = playAdapter
        XCTAssertTrue(playAdapter.initialize(with: fakeADM))
        XCTAssertTrue(playAdapter.initializePlayout())
        XCTAssertTrue(playAdapter.startPlayout())
        XCTAssertTrue(playAdapter.prepareForDeviceCallbacks(timing: StreamTiming(fmtOut, buffer: 0.01, latency: 0)))

        receiver.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        let frames = 480
        let sampleCount = frames * fmtOut.channels
        let buf = UnsafeMutablePointer<Int16>.allocate(capacity: sampleCount)
        defer { buf.deallocate() }

        // 1. Before verification: device-output pull MUST output all zeroes!
        playAdapter.playoutPull(buf, frames, fmtOut)
        XCTAssertTrue((0..<sampleCount).allSatisfy { buf[$0] == 0 }, "Unverified receiver device output must be 100% zeroes")

        // 2. After fresh verification: device-output pull passes non-zero 1234 samples!
        let goodPrflx = SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "vpn",
            remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
        )
        receiver.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: 60_005_000, selectedPair: goodPrflx))
        XCTAssertTrue(receiver.isBoundaryVerified)
        playAdapter.playoutPull(buf, frames, fmtOut)
        XCTAssertEqual(buf[0], 1234, "Verified receiver device output must pass audio")

        // 3. Path change (`recheckBoundary()`): WITHOUT unrouting from PlayoutRouter, device output IMMEDIATELY zeroes!
        clockNs.withLock { $0 += 10_000_000 }
        receiver.recheckBoundary()
        playAdapter.playoutPull(buf, frames, fmtOut)
        XCTAssertTrue((0..<sampleCount).allSatisfy { buf[$0] == 0 }, "Boundary revocation must zero receiver device output immediately before unroute")

        // 4. Fresh re-verification after cache lifetime brings playout right back!
        clockNs.withLock { $0 += 100_000_000 }
        receiver.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: 60_015_000, selectedPair: goodPrflx))
        XCTAssertTrue(receiver.isBoundaryVerified)
        playAdapter.playoutPull(buf, frames, fmtOut)
        XCTAssertEqual(buf[0], 1234, "Playout must return after legitimate re-verification")
    }

    // MARK: - close() states open/closing/closed, shared completion, callback reentrancy

    func testConcurrentCloseWaitsForSharedCompletionAfterAudioRevocationAndQuiescence() throws {
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 70_000_000_000)

        var config = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StaticBoundaryChecker(valid: true)
        )
        config.monotonicClockNs = { clockNs.withLock { $0 } }

        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut, configuration: config)
        XCTAssertEqual(sender.closeState, .open)
        XCTAssertTrue(sender.captureAdapter?.initializeRecording() == true)
        XCTAssertTrue(sender.captureAdapter?.startRecording() == true)
        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )
        sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: 70_005_000, selectedPair: makeMatchingPair()))
        XCTAssertTrue(sender.isAudioGateOpen)
        XCTAssertEqual(fanOut.attachedConsumerCount, 1)

        // Pause the first close() strictly in `.closing` state (after synchronous audio revocation,
        // before adapter detach / resource disposal / `.closed`).
        let enteredTeardown = DispatchSemaphore(value: 0)
        let releaseTeardown = DispatchSemaphore(value: 0)
        sender.testingHookDuringTeardownBeforeFinish = {
            enteredTeardown.signal()
            releaseTeardown.wait()
        }

        let caller1Done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            sender.close(reason: .cancelled)
            caller1Done.signal()
        }
        XCTAssertEqual(enteredTeardown.wait(timeout: .now() + .seconds(10)), .success)

        // While `.closing`: audio MUST already be revoked synchronously, yet `isClosed` MUST still be false!
        XCTAssertEqual(sender.closeState, .closing)
        XCTAssertFalse(sender.isClosed, "isClosed must remain false while teardown is still in .closing")
        XCTAssertFalse(sender.authorization.isOpen, "Authorization must be revoked synchronously before .closing teardown runs")
        XCTAssertFalse(sender.isAudioGateOpen)

        let before = sender.captureAdapter?.deliveredCallbacks ?? -1
        let samples = [Int16](repeating: 444, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: 1) }
        XCTAssertEqual(sender.captureAdapter?.deliveredCallbacks, before, "Zero audio may pass during .closing")

        // Spawn 3 concurrent callers of close(): NONE may return until the first teardown finishes!
        let concurrentReturned = RTAtomicInt32(0)
        let concurrentGroup = DispatchGroup()
        for _ in 0..<3 {
            concurrentGroup.enter()
            DispatchQueue.global().async {
                sender.close(reason: .unavailable)
                concurrentReturned.addAndFetch(1)
                concurrentGroup.leave()
            }
        }

        // Wait 50 ms while teardown is paused: zero concurrent callers may have returned prematurely!
        usleep(50_000)
        XCTAssertEqual(concurrentReturned.load(), 0, "Concurrent close() callers must wait for shared completion instead of returning while .closing")
        XCTAssertEqual(sender.closeState, .closing)

        // Release teardown: ALL callers wake only after `.closed`, adapters detached, resources gone!
        releaseTeardown.signal()
        XCTAssertEqual(caller1Done.wait(timeout: .now() + .seconds(10)), .success)
        XCTAssertEqual(concurrentGroup.wait(timeout: .now() + .seconds(10)), .success)
        XCTAssertEqual(concurrentReturned.load(), 3)
        XCTAssertEqual(sender.closeState, .closed)
        XCTAssertTrue(sender.isClosed)
        XCTAssertEqual(fanOut.attachedConsumerCount, 0, "CaptureFanOut slot must be detached before close() returns")
    }

    func testCloseCalledFromLinkCallbacksNeverDeadlocks() async throws {
        // Case A: close() called from inside `onEvent` (both on `.channelOpen` AND reentrantly on `.closed`)!
        do {
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
            let closedDelivered = expectation(description: "closed delivered after onEvent reentrant close")
            let eventsSeen = OSAllocatedUnfairLock<Int>(initialState: 0)
            sender.onEvent = { [weak sender] ev in
                eventsSeen.withLock { $0 += 1 }
                switch ev {
                case .channelOpen:
                    // Reentrant close() from eventQueue callback (first caller)!
                    sender?.close(reason: .cancelled)
                case .closed:
                    // Second reentrant close() from eventQueue during `.closing`!
                    sender?.close(reason: .cancelled)
                    closedDelivered.fulfill()
                default:
                    break
                }
            }
            sender.injectDataChannelStateForTesting(.open)
            await fulfillment(of: [closedDelivered], timeout: 10.0)
            // External close() joins shared completion and returns once `.closed`!
            sender.close()
            XCTAssertEqual(sender.closeState, .closed)
            XCTAssertTrue(sender.isClosed)
            XCTAssertEqual(fanOut.attachedConsumerCount, 0)
        }

        // Case B: External close() racing concurrently with `onEvent` calling close()!
        do {
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
            let inEvent = DispatchSemaphore(value: 0)
            let releaseEvent = DispatchSemaphore(value: 0)
            sender.onEvent = { [weak sender] ev in
                if case .channelOpen = ev {
                    inEvent.signal()
                    _ = releaseEvent.wait(timeout: .now() + .seconds(10))
                    // External thread is ALREADY inside close() waiting on eventQueue.sync!
                    // Calling close() here MUST NOT deadlock!
                    sender?.close(reason: .cancelled)
                }
            }
            sender.injectDataChannelStateForTesting(.open)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    _ = inEvent.wait(timeout: .now() + .seconds(10))
                    cont.resume()
                }
            }

            let extDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                sender.close(reason: .cancelled)
                extDone.signal()
            }
            try await Task.sleep(nanoseconds: 25_000_000)
            releaseEvent.signal()

            let finished = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                DispatchQueue.global().async {
                    cont.resume(returning: extDone.wait(timeout: .now() + .seconds(10)) == .success)
                }
            }
            XCTAssertTrue(finished, "Racing external close() with onEvent reentrant close() must not deadlock")
            XCTAssertEqual(sender.closeState, .closed)
            XCTAssertEqual(fanOut.attachedConsumerCount, 0)
        }

        // Case C: close() called from inside `interfaceChecker.verify` (on `workQueue`)!
        do {
            final class ClosingChecker: BoundaryInterfaceChecking, @unchecked Sendable {
                let linkBox = OSAllocatedUnfairLock<RTCLink?>(initialState: nil)
                func verify(localAddress: String, interfaceIndex: UInt32) -> Bool {
                    linkBox.withLock { $0 }?.close(reason: .boundaryViolation)
                    return true
                }
            }
            let checker = ClosingChecker()
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: checker)
            )
            checker.linkBox.withLock { $0 = sender }
            sender.recheckBoundary()
            await sender.flushWorkQueueForTesting()
            sender.close()
            XCTAssertEqual(sender.closeState, .closed)
            XCTAssertEqual(fanOut.attachedConsumerCount, 0)
        }
    }

    // MARK: - Single per-peer statistics collector (serialize, drain & drop dead)

    func testSingleCollectorSerializesAllThreePathsDrainsAndDropsInvalidatedStalledCollection() async throws {
        /// Models WebRTC's `RTCStatsCollector::GetStatsReport` coalescing (`rtc_stats_collector.cc:1361`):
        /// if a second native stats call overlaps an outstanding collection, WebRTC coalesces it into
        /// the already-running collection and delivers the earlier collection's snapshot to both callers.
        final class CoalescingNativeStatsDouble: @unchecked Sendable {
            private struct State {
                var currentSnapshot: RTCStatisticsSnapshot?
                var holdRemaining: Int = 0
                var totalNativeRequests: Int = 0
                var coalescedOverlapCount: Int = 0
                var activeNativeCount: Int = 0
                var maxConcurrentNative: Int = 0
                var activeCollectionSnapshot: RTCStatisticsSnapshot?
                var activeCallbacks: [@Sendable (RTCStatisticsSnapshot?) -> Void] = []
                var startedWaiters: [CheckedContinuation<Void, Never>] = []
                var startedCollections: Int = 0
            }

            private let lock = OSAllocatedUnfairLock<State>(initialState: State())

            func setSnapshot(_ snap: RTCStatisticsSnapshot?) {
                lock.withLock { $0.currentSnapshot = snap }
            }

            func holdNextCollections(_ count: Int) {
                lock.withLock { $0.holdRemaining = count }
            }

            var totalNativeRequests: Int { lock.withLock { $0.totalNativeRequests } }
            var coalescedOverlapCount: Int { lock.withLock { $0.coalescedOverlapCount } }
            var maxConcurrentNative: Int { lock.withLock { $0.maxConcurrentNative } }
            var startedCollections: Int { lock.withLock { $0.startedCollections } }

            func request(
                _ requestID: UInt64,
                completion: @escaping @Sendable (RTCStatisticsSnapshot?) -> Void
            ) {
                let immediate: (RTCStatisticsSnapshot?, [@Sendable (RTCStatisticsSnapshot?) -> Void])? = lock.withLock { state in
                    state.totalNativeRequests += 1
                    state.activeNativeCount += 1
                    if state.activeNativeCount > state.maxConcurrentNative {
                        state.maxConcurrentNative = state.activeNativeCount
                    }
                    if !state.activeCallbacks.isEmpty {
                        // Exact WebRTC coalescing: attach onto the ALREADY-STALLED collection!
                        state.coalescedOverlapCount += 1
                        state.activeCallbacks.append(completion)
                        return nil
                    }
                    let captured = state.currentSnapshot
                    state.startedCollections += 1
                    let waiters = state.startedWaiters
                    state.startedWaiters = []
                    for w in waiters { w.resume() }

                    if state.holdRemaining > 0 {
                        state.holdRemaining -= 1
                        state.activeCollectionSnapshot = captured
                        state.activeCallbacks = [completion]
                        return nil
                    }
                    state.activeNativeCount = max(0, state.activeNativeCount - 1)
                    return (captured, [completion])
                }
                if let immediate {
                    DispatchQueue.global(qos: .userInitiated).async {
                        for cb in immediate.1 {
                            cb(immediate.0)
                        }
                    }
                }
            }

            func waitForStartedCollections(atLeast target: Int, timeoutSeconds: Double = 2.0) async -> Bool {
                let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds * 1_000_000_000)
                while DispatchTime.now().uptimeNanoseconds < deadline {
                    if lock.withLock({ $0.startedCollections >= target }) {
                        return true
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                return lock.withLock { $0.startedCollections >= target }
            }

            func releaseHeldCollection() {
                let batch: (RTCStatisticsSnapshot?, [@Sendable (RTCStatisticsSnapshot?) -> Void]) = lock.withLock { state in
                    let snap = state.activeCollectionSnapshot
                    let cbs = state.activeCallbacks
                    state.activeCollectionSnapshot = nil
                    state.activeCallbacks = []
                    state.activeNativeCount = max(0, state.activeNativeCount - cbs.count)
                    return (snap, cbs)
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    for cb in batch.1 {
                        cb(batch.0)
                    }
                }
            }
        }

        let goodPrflx = SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "vpn",
            remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
        )
        let foreignPair = SelectedCandidatePairSnapshot(
            localAddress: "192.0.2.16", localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "unknown",
            remoteAddress: "100.64.30.1", remotePort: 52_999, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 8.0
        )

        // Subcase A: Polling collection stalled across revocation AND > 60 ms while post-revocation pair is FOREIGN.
        // Without a single per-peer collector, verification / polling / fetchStatistics() overlap the stalled
        // collection, WebRTC coalesces them into the pre-revocation collection, and pre-revocation evidence
        // falsely re-authorizes the link on the new epoch!
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 200_000_000_000)
            let coalescer = CoalescingNativeStatsDouble()
            let cacheLifetimeNs: UInt64 = 60_000_000

            var config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: true)
            )
            config.monotonicClockNs = { monoNs.withLock { $0 } }
            config.statsCacheLifetimeNs = cacheLifetimeNs
            config.testingFreshnessRetryDelayMs = 2
            config.testingNativeStatsRequester = { reqID, completion in
                coalescer.request(reqID, completion: completion)
            }

            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router, configuration: config)
            defer { receiver.close() }
            receiver.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            // 1. Initial legitimate verification (packets = 5).
            coalescer.setSnapshot(makeSnapshot(timestampUs: 1_700_000_000_000_000, selectedPair: goodPrflx, inboundPacketsReceived: 5))
            let initial = await receiver.fetchStatistics()
            XCTAssertEqual(initial?.inboundAudio?.packetsReceived, 5)
            XCTAssertTrue(receiver.isBoundaryVerified)
            XCTAssertEqual(coalescer.totalNativeRequests, 1)

            // 2. Start a polling collection capturing PRE-REVOCATION good evidence (packets = 10) and STALL it!
            coalescer.setSnapshot(makeSnapshot(timestampUs: 1_700_000_000_010_000, selectedPair: goodPrflx, inboundPacketsReceived: 10))
            coalescer.holdNextCollections(1)
            receiver.triggerPeriodicStatsPollForTesting()
            let startedPoll = await coalescer.waitForStartedCollections(atLeast: 2)
            XCTAssertTrue(startedPoll)
            XCTAssertTrue(receiver.hasInFlightStatsRequestForTesting)

            // 3. Revoke while that native collection is stalled, advance monotonic clock > 60 ms,
            //    and change the live peer state to a FOREIGN pair (packets = 99)!
            monoNs.withLock { $0 += 10_000_000 }
            receiver.recheckBoundary()
            await receiver.flushWorkQueueForTesting()
            XCTAssertFalse(receiver.isBoundaryVerified)
            XCTAssertFalse(receiver.authorization.isOpen)

            coalescer.setSnapshot(makeSnapshot(timestampUs: 1_700_000_000_090_000, selectedPair: foreignPair, inboundPacketsReceived: 99))
            monoNs.withLock { $0 += cacheLifetimeNs + 20_000_000 } // strictly past 60 ms cache lifetime!

            // Fire ALL THREE paths (verification via recheck/retry, periodic poll, explicit fetchStatistics)
            // while the invalidated native request is STILL stalled!
            receiver.triggerPeriodicStatsPollForTesting()
            let fetchAfterRevoke = Task { await receiver.fetchStatistics() }
            try await Task.sleep(nanoseconds: 25_000_000)
            await receiver.flushWorkQueueForTesting()

            // ZERO overlapping native requests may be issued while the dead request is still outstanding!
            XCTAssertEqual(coalescer.totalNativeRequests, 2, "Must NOT issue a new native request before dead collection drains")
            XCTAssertEqual(coalescer.coalescedOverlapCount, 0, "Zero WebRTC stats coalescing overlaps allowed")
            XCTAssertEqual(coalescer.maxConcurrentNative, 1)
            XCTAssertEqual(receiver.maxConcurrentNativeStatsRequestsForTesting, 1)
            XCTAssertFalse(receiver.isBoundaryVerified, "Must remain unverified while dead collection has not drained")

            // 4. Release the stalled pre-revocation collection: it must be DRAINED AND DROPPED,
            //    and ONLY THEN is native request #3 issued (which sees foreignPair and closes the link)!
            coalescer.releaseHeldCollection()
            let fetched = await fetchAfterRevoke.value
            XCTAssertNil(fetched, "fetchStatistics() must return nil after fresh post-drain collection observes foreignPair")
            XCTAssertTrue(receiver.isClosed, "Fresh post-drain collection observing foreignPair must close the link")
            XCTAssertEqual(receiver.boundaryViolationCount, 1)
            XCTAssertEqual(receiver.receivedAudioPackets, 5, "Neither the dead pre-revocation collection (10) nor foreign collection (99) may advance packets")
            XCTAssertEqual(receiver.discardedDeadStatsCountForTesting, 1)
            XCTAssertEqual(coalescer.totalNativeRequests, 3, "Fresh native request #3 must issue strictly after dead request #2 drained")
            XCTAssertEqual(coalescer.coalescedOverlapCount, 0)
            XCTAssertEqual(coalescer.maxConcurrentNative, 1)
            XCTAssertEqual(receiver.maxConcurrentNativeStatsRequestsForTesting, 1)
        }

        // Subcase B: Stalled fetchStatistics() across revocation + > 60 ms -> dead fetch returns nil,
        // queued post-revocation fetch waits until dead drains, then gets fresh post-revocation snapshot;
        // plus live same-epoch overlap shares the single native request.
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 250_000_000_000)
            let coalescer = CoalescingNativeStatsDouble()
            let cacheLifetimeNs: UInt64 = 60_000_000

            var config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: true)
            )
            config.monotonicClockNs = { monoNs.withLock { $0 } }
            config.statsCacheLifetimeNs = cacheLifetimeNs
            config.testingFreshnessRetryDelayMs = 2
            config.testingNativeStatsRequester = { reqID, completion in
                coalescer.request(reqID, completion: completion)
            }

            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router, configuration: config)
            defer { receiver.close() }
            receiver.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            // Hold request #1 (pre-revocation packets = 15).
            coalescer.setSnapshot(makeSnapshot(timestampUs: 1_700_000_000_015_000, selectedPair: goodPrflx, inboundPacketsReceived: 15))
            coalescer.holdNextCollections(2)
            let deadFetch = Task { await receiver.fetchStatistics() }
            let started1 = await coalescer.waitForStartedCollections(atLeast: 1)
            XCTAssertTrue(started1)

            // Revoke & advance monotonic clock > 60 ms, set fresh post-revocation snapshot (packets = 42).
            monoNs.withLock { $0 += 10_000_000 }
            receiver.recheckBoundary()
            await receiver.flushWorkQueueForTesting()
            monoNs.withLock { $0 += cacheLifetimeNs + 20_000_000 }
            coalescer.setSnapshot(makeSnapshot(timestampUs: 1_700_000_000_095_000, selectedPair: goodPrflx, inboundPacketsReceived: 42))

            // Start fresh fetch #2 + periodic poll while dead request #1 is STILL held!
            let freshFetch = Task { await receiver.fetchStatistics() }
            receiver.triggerPeriodicStatsPollForTesting()
            try await Task.sleep(nanoseconds: 20_000_000)
            await receiver.flushWorkQueueForTesting()

            XCTAssertEqual(coalescer.totalNativeRequests, 1, "Fresh fetch and poll must wait for dead request #1 to drain")
            XCTAssertEqual(coalescer.coalescedOverlapCount, 0)

            // Release dead request #1 -> dropped! Request #2 starts right after drain and is ALSO held.
            coalescer.releaseHeldCollection()
            let deadResult = await deadFetch.value
            XCTAssertNil(deadResult, "Invalidated pre-revocation fetchStatistics() must return nil")
            let started2 = await coalescer.waitForStartedCollections(atLeast: 2)
            XCTAssertTrue(started2)
            XCTAssertEqual(receiver.receivedAudioPackets, 0, "Dropped pre-revocation collection must not publish packets=15")

            // While live fresh request #2 is in flight (same epoch), overlap another fetchStatistics() + poll:
            // must NOT start request #3!
            let sharedFetch = Task { await receiver.fetchStatistics() }
            receiver.triggerPeriodicStatsPollForTesting()
            try await Task.sleep(nanoseconds: 15_000_000)
            await receiver.flushWorkQueueForTesting()
            XCTAssertEqual(coalescer.totalNativeRequests, 2, "Live same-epoch requests must serialize through one native request")
            XCTAssertEqual(coalescer.coalescedOverlapCount, 0)

            coalescer.releaseHeldCollection()
            let freshResult = await freshFetch.value
            let sharedResult = await sharedFetch.value
            XCTAssertEqual(freshResult?.inboundAudio?.packetsReceived, 42)
            XCTAssertEqual(sharedResult?.inboundAudio?.packetsReceived, 42)
            XCTAssertTrue(receiver.isBoundaryVerified)
            XCTAssertTrue(receiver.authorization.isOpen)
            XCTAssertEqual(receiver.receivedAudioPackets, 42)
            XCTAssertEqual(coalescer.coalescedOverlapCount, 0)
            XCTAssertEqual(coalescer.maxConcurrentNative, 1)
            XCTAssertEqual(receiver.maxConcurrentNativeStatsRequestsForTesting, 1)
        }
    }

    // MARK: - Revocation closed-draining -> closed, and fail-closed on timeout with detached late wakeup

    func testClosedDrainingBlocksReopenAndTimeoutFailsClosedWithDetachedAdapter() async throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 1555, count: 480)

        // Part A: Callback suspended AFTER its final authorization read, ends within bound:
        // - State is `.closedDraining` while callback has not ended.
        // - Authorization CANNOT be opened again (even if monotonic clock passes 60 ms!).
        // - Transition is NOT reported complete (`selected: nil` withheld while draining).
        // - Once callback ends, state becomes `.closed`, transition completes, and fresh verification reopens cleanly.
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 300_000_000_000)
            var config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: true)
            )
            config.monotonicClockNs = { monoNs.withLock { $0 } }
            config.revocationQuiesceTimeoutNs = 500_000_000 // generous bound so Part A tests draining -> closed cleanly

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: config
            )
            defer { sender.close() }
            let adm = FakeADMDelegate()
            guard let cap = sender.captureAdapter else {
                XCTFail("Expected captureAdapter")
                return
            }
            adm.device = cap
            XCTAssertTrue(cap.initialize(with: adm))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())

            let transportEvents = OSAllocatedUnfairLock<[LinkBoundary?]>(initialState: [])
            sender.onEvent = { ev in
                if case .transport(_, _, let sel) = ev {
                    transportEvents.withLock { $0.append(sel) }
                }
            }

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertEqual(sender.authorization.revocationState, .open)
            XCTAssertTrue(sender.isAudioGateOpen)

            // Suspend callback AFTER its final authorization read, right before deliver(...)!
            let pausedAfterFinalRead = DispatchSemaphore(value: 0)
            let releaseCallback = DispatchSemaphore(value: 0)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                pausedAfterFinalRead.signal()
                _ = releaseCallback.wait(timeout: .now() + .seconds(2))
            }

            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(pausedAfterFinalRead.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertEqual(sender.authorization.admittedDeliveriesCount, 1)

            // Trigger revocation via ICE disconnect (async quiesce on workQueue) while callback is suspended!
            monoNs.withLock { $0 += 10_000_000 }
            sender.injectIceConnectionStateForTesting(.disconnected)

            // Immediately closed-draining!
            XCTAssertEqual(sender.authorization.revocationState, .closedDraining)
            XCTAssertFalse(sender.authorization.isOpen)

            // Even if monotonic clock advances > 60 ms while still draining, authorization CANNOT reopen!
            monoNs.withLock { $0 += 100_000_000 }
            let attemptWhileDraining = sender.authorization.tryAuthorizeOnWorkQueue(
                collection: sender.authorization.beginStatisticsCollection()
            )
            XCTAssertNotEqual(attemptWhileDraining, .authorized(newlyVerified: true, opened: true))
            XCTAssertEqual(sender.authorization.revocationState, .closedDraining)
            XCTAssertFalse(sender.authorization.isOpen)

            // Transition completion (`selected: nil`) MUST be withheld while callback has not ended!
            try await Task.sleep(nanoseconds: 25_000_000)
            let nilCountWhileDraining = transportEvents.withLock { $0.filter { $0 == nil }.count }
            XCTAssertEqual(nilCountWhileDraining, 0, "Revocation transition must not report complete while admitted callback is still running")

            // Release admitted callback -> drains to `.closed`, transition completes, then recovers cleanly!
            releaseCallback.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver(nil)
            await sender.flushWorkQueueForTesting()
            try await Task.sleep(nanoseconds: 15_000_000)

            XCTAssertEqual(sender.authorization.revocationState, .closed)
            XCTAssertFalse(sender.isClosed)
            let nilCountAfterDrain = transportEvents.withLock { $0.filter { $0 == nil }.count }
            XCTAssertEqual(nilCountAfterDrain, 1, "Transition must report complete once admitted callback ends")

            // Restore ICE + fresh verification -> opens cleanly!
            sender.injectIceConnectionStateForTesting(.connected)
            await sender.flushWorkQueueForTesting()
            monoNs.withLock { $0 += 100_000_000 }
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertEqual(sender.authorization.revocationState, .open)
            XCTAssertTrue(sender.isAudioGateOpen)
        }

        // Part B: Callback suspended AFTER its final authorization read BEYOND the quiesce bound,
        // tested across ALL revocation entry points (recheckBoundary, setGate(false), ICE disconnect,
        // PC disconnect, selected pair change):
        // - Fails closed FOR GOOD (`.failedClosed`, `closeState == .closed`, `.closed(.unavailable)` emitted,
        //   NO recoverable `selected: nil`, cannot reopen!).
        // - When the callback wakes up late, it finds its adapter ALREADY detached from anything that could send,
        //   exits cleanly without crash/hang, and the abandoned slot reclaims to `.free`.
        enum RevokeTrigger: String, CaseIterable {
            case recheckBoundary
            case setGateFalse
            case iceDisconnect
            case peerConnectionDisconnect
            case candidatePairChange
        }

        for trigger in RevokeTrigger.allCases {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 350_000_000_000)
            let timeoutCount = RTAtomicInt32(0)
            var config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: true)
            )
            config.monotonicClockNs = { monoNs.withLock { $0 } }
            config.revocationQuiesceTimeoutNs = 30_000_000 // 30 ms deterministic bound for fast multi-path coverage
            config.onRevocationQuiesceTimeout = { _ in timeoutCount.addAndFetch(1) }

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: config
            )
            let adm = FakeADMDelegate()
            guard let cap = sender.captureAdapter else {
                XCTFail("Expected captureAdapter for \(trigger)")
                return
            }
            adm.device = cap
            XCTAssertTrue(cap.initialize(with: adm))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())

            let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
            let nilTransports = RTAtomicInt32(0)
            sender.onEvent = { ev in
                switch ev {
                case .closed(let r):
                    closedReasons.withLock { $0.append(r) }
                case .transport(_, _, let sel) where sel == nil:
                    nilTransports.addAndFetch(1)
                default:
                    break
                }
            }

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertTrue(sender.isAudioGateOpen)
            XCTAssertEqual(fanOut.attachedConsumerCount, 1)

            // Suspend callback AFTER final authorization read; record what it observes when waking up late!
            let pausedAfterFinalRead = DispatchSemaphore(value: 0)
            let releaseLateCallback = DispatchSemaphore(value: 0)
            let observedDetachedOnLateWakeup = RTAtomicInt32(0)
            let observedNotRecordingOnLateWakeup = RTAtomicInt32(0)
            let observedLinkClosedOnLateWakeup = RTAtomicInt32(0)
            let observedFanOutEmptyOnLateWakeup = RTAtomicInt32(0)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver { [weak cap, weak sender, weak fanOut] in
                pausedAfterFinalRead.signal()
                _ = releaseLateCallback.wait(timeout: .now() + .seconds(3))
                if cap?.isDetachedForTesting == true { observedDetachedOnLateWakeup.store(1) }
                if cap?.isRecording == false { observedNotRecordingOnLateWakeup.store(1) }
                if sender?.isClosed == true { observedLinkClosedOnLateWakeup.store(1) }
                if fanOut?.attachedConsumerCount == 0 { observedFanOutEmptyOnLateWakeup.store(1) }
            }

            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 2)
                }
                audioDone.signal()
            }
            XCTAssertEqual(pausedAfterFinalRead.wait(timeout: .now() + .seconds(2)), .success)

            // Trigger revocation and let it exceed the quiesce bound while callback stays stalled!
            let testBoundary = sampleBoundary
            monoNs.withLock { $0 += 10_000_000 }
            let triggerDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                switch trigger {
                case .recheckBoundary:
                    sender.recheckBoundary()
                case .setGateFalse:
                    sender.setGate(false)
                case .iceDisconnect:
                    sender.injectIceConnectionStateForTesting(.disconnected)
                case .peerConnectionDisconnect:
                    sender.injectPeerConnectionStateForTesting(.disconnected)
                case .candidatePairChange:
                    sender.injectSelectedPairForTesting(
                        localSDP: "candidate:1 1 udp 2122260223 \(testBoundary.localAddress) 51000 typ host",
                        remoteSDP: "candidate:2 1 udp 2122260223 \(testBoundary.remoteAddress) 52000 typ host"
                    )
                }
                triggerDone.signal()
            }

            // Wait for link to fail closed FOR GOOD while the callback is STILL stalled!
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline && !sender.isClosed {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(triggerDone.wait(timeout: .now() + .seconds(2)), .success)

            XCTAssertEqual(sender.closeState, .closed, "\(trigger): link must fail closed after quiesce timeout even while callback is stalled")
            XCTAssertTrue(sender.isClosed, "\(trigger): link must report isClosed == true")
            XCTAssertEqual(sender.authorization.revocationState, .failedClosed, "\(trigger): auth must be .failedClosed")
            XCTAssertTrue(sender.authorization.isPermanentlyRevoked, "\(trigger): auth must be permanently revoked")
            XCTAssertEqual(closedReasons.withLock { $0 }, [.unavailable], "\(trigger): link must emit .closed(.unavailable)")
            XCTAssertEqual(nilTransports.load(), 0, "\(trigger): failed revocation must NOT report recoverable transition complete")
            XCTAssertEqual(timeoutCount.load(), 1, "\(trigger): quiesce timeout must be reported once")
            XCTAssertEqual(fanOut.attachedConsumerCount, 0, "\(trigger): adapter must be detached from fanOut before fail-closed completes")
            XCTAssertTrue(cap.isDetachedForTesting, "\(trigger): adapter must be marked detached")
            XCTAssertFalse(cap.isRecording, "\(trigger): adapter must not be recording")

            // Attempts to reopen MUST fail permanently!
            monoNs.withLock { $0 += 100_000_000 }
            sender.setGate(true)
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertEqual(
                sender.authorization.tryAuthorizeOnWorkQueue(collection: sender.authorization.beginStatisticsCollection()),
                .permanentlyClosed,
                "\(trigger): failed-closed link must NEVER reopen"
            )
            XCTAssertFalse(sender.isAudioGateOpen)
            XCTAssertFalse(sender.isBoundaryVerified)

            // NOW wake up the stalled callback LATE: it must find its adapter already detached from anything that could send!
            releaseLateCallback.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertEqual(observedDetachedOnLateWakeup.load(), 1, "\(trigger): late callback must find adapter detached")
            XCTAssertEqual(observedNotRecordingOnLateWakeup.load(), 1, "\(trigger): late callback must find adapter not recording")
            XCTAssertEqual(observedLinkClosedOnLateWakeup.load(), 1, "\(trigger): late callback must find link closed")
            XCTAssertEqual(observedFanOutEmptyOnLateWakeup.load(), 1, "\(trigger): late callback must find fanOut detached")

            // Abandoned slot must reclaim cleanly back to `.free` once the late callback exits!
            let reclaimDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < reclaimDeadline && fanOut.abandonedSlotCountForTesting > 0 {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 0, "\(trigger): abandoned slot must reclaim after late callback exits")
            XCTAssertEqual(sender.authorization.admittedDeliveriesCount, 0)
        }
    }

    // MARK: - Invalidation, quiescence, and reauthorization ordered on workQueue

    func testRecheckInvalidationPublishedBeforeLaterReadinessAndSupersededDropped() async throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 1888, count: 480)
        let cacheLifetimeNs: UInt64 = 60_000_000

        // Subcase A (invalidation published strictly before reauthorized readiness):
        // Admitted capture callback takes 75 ms (> 60 ms stats cache lifetime, < 100 ms quiesce bound)
        // while `recheckBoundary()` runs AND periodic polling ticks at > 60 ms!
        // Invalidation (`selected: nil`) MUST be published strictly BEFORE reauthorized readiness (`selected: boundary`),
        // and the final observed transport event MUST be `selected == boundary` (never stuck at `nil`)!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 400_000_000_000)
            let goodSnap = makeSnapshot(selectedPair: makeMatchingPair())
            var config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: true)
            )
            config.monotonicClockNs = { monoNs.withLock { $0 } }
            config.statsCacheLifetimeNs = cacheLifetimeNs
            config.revocationQuiesceTimeoutNs = 500_000_000
            config.testingFreshnessRetryDelayMs = 2
            config.testingStatsProvider = { goodSnap }

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: config
            )
            defer { sender.close() }
            let adm = FakeADMDelegate()
            guard let cap = sender.captureAdapter else {
                XCTFail("Expected captureAdapter")
                return
            }
            adm.device = cap
            XCTAssertTrue(cap.initialize(with: adm))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())

            let transportEvents = OSAllocatedUnfairLock<[LinkBoundary?]>(initialState: [])
            sender.onEvent = { ev in
                if case .transport(_, _, let selected) = ev {
                    transportEvents.withLock { $0.append(selected) }
                }
            }

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(goodSnap)
            try await Task.sleep(nanoseconds: 15_000_000)
            XCTAssertEqual(transportEvents.withLock { $0 }, [sampleBoundary])

            // Suspend an admitted capture callback right before deliver!
            let paused = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                paused.signal()
                _ = release.wait(timeout: .now() + .seconds(2))
            }
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(paused.wait(timeout: .now() + .seconds(2)), .success)

            // Trigger `recheckBoundary()`: must enqueue onto workQueue WITHOUT waiting on caller thread!
            monoNs.withLock { $0 += 10_000_000 }
            sender.recheckBoundary()
            XCTAssertEqual(sender.authorization.revocationState, .closedDraining)

            // Advance monotonic clock past 60 ms while callback is STILL running and fire periodic polling!
            monoNs.withLock { $0 += cacheLifetimeNs + 15_000_000 }
            sender.triggerPeriodicStatsPollForTesting()
            try await Task.sleep(nanoseconds: 25_000_000)

            // While callback is still draining: neither `selected: nil` nor new readiness may be published yet!
            XCTAssertFalse(sender.isBoundaryVerified, "Polling must NOT reauthorize while recheckBoundary is draining")
            XCTAssertEqual(transportEvents.withLock { $0 }, [sampleBoundary])

            // Release admitted callback -> workQueue finishes quiescence, publishes `selected: nil` FIRST,
            // and THEN polling/verification reverifies and publishes `selected: boundary` SECOND!
            release.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver(nil)

            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline && transportEvents.withLock({ $0.count < 3 }) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            await sender.flushWorkQueueForTesting()
            try await Task.sleep(nanoseconds: 20_000_000)

            XCTAssertTrue(sender.isBoundaryVerified)
            XCTAssertTrue(sender.isAudioGateOpen)
            XCTAssertEqual(
                transportEvents.withLock { $0 },
                [sampleBoundary, nil, sampleBoundary],
                "Invalidation notice (nil) MUST be published strictly BEFORE reauthorized readiness (boundary)"
            )
        }

        // Subcase B (caller thread preempted AFTER synchronous revocation and BEFORE `workQueue.async` runs):
        // Even if polling fires after 60 ms BEFORE `recheckBoundary()` reaches `workQueue.async`,
        // `pendingWorkQueueRevocationEpoch` prevents early reauthorization so invalidation is STILL
        // published strictly before later readiness!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 450_000_000_000)
            let goodSnap = makeSnapshot(selectedPair: makeMatchingPair())
            var config = RTCLinkConfiguration(
                statsPollIntervalMs: 0,
                interfaceChecker: StaticBoundaryChecker(valid: true)
            )
            config.monotonicClockNs = { monoNs.withLock { $0 } }
            config.statsCacheLifetimeNs = cacheLifetimeNs
            config.testingFreshnessRetryDelayMs = 2
            config.testingStatsProvider = { goodSnap }

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: config
            )
            defer { sender.close() }
            let adm = FakeADMDelegate()
            guard let cap = sender.captureAdapter else {
                XCTFail("Expected captureAdapter")
                return
            }
            adm.device = cap
            XCTAssertTrue(cap.initialize(with: adm))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())

            let transportEvents = OSAllocatedUnfairLock<[LinkBoundary?]>(initialState: [])
            sender.onEvent = { ev in
                if case .transport(_, _, let selected) = ev {
                    transportEvents.withLock { $0.append(selected) }
                }
            }

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(goodSnap)
            try await Task.sleep(nanoseconds: 15_000_000)
            XCTAssertEqual(transportEvents.withLock { $0 }, [sampleBoundary])

            let pausedBeforeEnqueue = DispatchSemaphore(value: 0)
            let releaseEnqueue = DispatchSemaphore(value: 0)
            sender.testingHookBeforeEnqueueRecheckWork = {
                pausedBeforeEnqueue.signal()
                _ = releaseEnqueue.wait(timeout: .now() + .seconds(2))
            }

            let recheckDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                monoNs.withLock { $0 += 10_000_000 }
                sender.recheckBoundary()
                recheckDone.signal()
            }
            XCTAssertEqual(pausedBeforeEnqueue.wait(timeout: .now() + .seconds(2)), .success)

            // Polling fires AFTER 60 ms while `recheckBoundary()` is paused before enqueueing onto workQueue!
            monoNs.withLock { $0 += cacheLifetimeNs + 15_000_000 }
            sender.triggerPeriodicStatsPollForTesting()
            await sender.flushWorkQueueForTesting()
            XCTAssertFalse(sender.isBoundaryVerified, "Polling must NOT reauthorize ahead of pending workQueue invalidation")
            XCTAssertFalse(sender.isAudioGateOpen)

            // Resume `recheckBoundary()`: invalidation publishes FIRST, then readiness publishes SECOND!
            releaseEnqueue.signal()
            XCTAssertEqual(recheckDone.wait(timeout: .now() + .seconds(2)), .success)
            sender.testingHookBeforeEnqueueRecheckWork = nil

            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline && transportEvents.withLock({ $0.count < 3 }) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            await sender.flushWorkQueueForTesting()
            try await Task.sleep(nanoseconds: 20_000_000)

            XCTAssertTrue(sender.isBoundaryVerified)
            XCTAssertTrue(sender.isAudioGateOpen)
            XCTAssertEqual(
                transportEvents.withLock { $0 },
                [sampleBoundary, nil, sampleBoundary],
                "Even with pre-enqueue delay, invalidation (nil) MUST precede later readiness (boundary)"
            )

            // Subcase C: A superseded invalidation notification (for an epoch <= publishedReadinessEpoch)
            // MUST be dropped and NEVER publish `selected: nil` after readiness!
            let currentVerifiedEpoch = sender.authorization.currentEpoch
            sender.injectSupersededInvalidationNoticeForTesting(epoch: currentVerifiedEpoch)
            sender.injectSupersededInvalidationNoticeForTesting(epoch: currentVerifiedEpoch - 1)
            try await Task.sleep(nanoseconds: 15_000_000)

            XCTAssertEqual(sender.supersededInvalidationDropCountForTesting, 2)
            XCTAssertEqual(
                transportEvents.withLock { $0 },
                [sampleBoundary, nil, sampleBoundary],
                "Superseded invalidation notices must be dropped without emitting selected: nil"
            )
            XCTAssertTrue(sender.isBoundaryVerified)
            XCTAssertTrue(sender.isAudioGateOpen)

            // Subcase D: `recheckBoundary()` followed immediately by `setGate(false)` BEFORE `recheckBoundary()`'s
            // workQueue handler runs must still clear `pendingWorkQueueRevocationEpoch` so recovery succeeds!
            let pausedBeforeRecheckD = DispatchSemaphore(value: 0)
            let releaseRecheckD = DispatchSemaphore(value: 0)
            sender.testingHookBeforeEnqueueRecheckWork = {
                pausedBeforeRecheckD.signal()
                _ = releaseRecheckD.wait(timeout: .now() + .seconds(2))
            }
            let recheckDDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                monoNs.withLock { $0 += 10_000_000 }
                sender.recheckBoundary()
                recheckDDone.signal()
            }
            XCTAssertEqual(pausedBeforeRecheckD.wait(timeout: .now() + .seconds(2)), .success)
            monoNs.withLock { $0 += 5_000_000 }
            sender.setGate(false)
            releaseRecheckD.signal()
            XCTAssertEqual(recheckDDone.wait(timeout: .now() + .seconds(2)), .success)
            sender.testingHookBeforeEnqueueRecheckWork = nil
            await sender.flushWorkQueueForTesting()

            XCTAssertFalse(sender.authorization.hasPendingWorkQueueRevocation, "pendingWorkQueueRevocationEpoch must clear even when setGate(false) advanced epoch concurrently")
            sender.setGate(true)
            monoNs.withLock { $0 += cacheLifetimeNs + 15_000_000 }
            sender.evaluateBoundarySnapshotSyncForTesting(goodSnap)
            XCTAssertTrue(sender.isBoundaryVerified)
            XCTAssertTrue(sender.isAudioGateOpen)
        }
    }

    // MARK: - WebRTC Connect-Time Tuning Defaults

    func testFactoryConfigurationDefaults() throws {
        XCTAssertFalse(RTCFactoryConfig.defaultFieldTrials.contains("UseNWPathMonitor"))
        XCTAssertTrue(RTCFactoryConfig.defaultFieldTrials.contains("WebRTC-IceHandshakeDtls/Enabled/"))
        XCTAssertTrue(RTCFactoryConfig.defaultFieldTrials.contains("WebRTC-EnableDtlsPqc/Disabled/"))

        let cfg = try RTCFactoryConfig.makePeerConfiguration()
        XCTAssertEqual(cfg.iceCheckMinInterval?.intValue, 2)
        XCTAssertEqual(cfg.iceCheckIntervalStrongConnectivity?.intValue, 250)
        XCTAssertEqual(cfg.iceCheckIntervalWeakConnectivity?.intValue, 25)
        XCTAssertTrue(cfg.enableSctpSnap)
        XCTAssertEqual(cfg.rtcpAudioReportIntervalMs, 1000)
        XCTAssertTrue(cfg.disableLinkLocalNetworks)
        XCTAssertFalse(cfg.enableIceGatheringOnAnyAddressPorts)
        XCTAssertEqual(cfg.tcpCandidatePolicy, .disabled)
        XCTAssertEqual(cfg.bundlePolicy, .maxBundle)
        XCTAssertEqual(cfg.rtcpMuxPolicy, .require)
    }

    // MARK: - Cherry-pick 7a1b9b7: Narrow RFC 7675 consent-freshness `in-progress` exception in single collector

    func testConsentFreshnessInProgressExceptionStaysNarrowAndExpiresOnConsentLoss() async throws {
        let cacheLifetimeNs: UInt64 = 60_000_000

        func makePair(
            localAddress: String = "100.64.10.1",
            localPort: UInt16 = 51_000,
            localProtocol: String = "udp",
            remoteAddress: String = "100.64.20.1",
            remotePort: UInt16 = 52_000,
            remoteProtocol: String = "udp",
            remoteType: String = "host",
            state: String? = "succeeded",
            nominated: Bool = true
        ) -> SelectedCandidatePairSnapshot {
            SelectedCandidatePairSnapshot(
                localAddress: localAddress,
                localPort: localPort,
                localProtocol: localProtocol,
                localCandidateType: "host",
                localNetworkType: "vpn",
                remoteAddress: remoteAddress,
                remotePort: remotePort,
                remoteProtocol: remoteProtocol,
                remoteCandidateType: remoteType,
                state: state,
                nominated: nominated,
                currentRoundTripTimeMs: 2.0
            )
        }

        // 1. Never allowed for a FIRST authorization (even on exact matching nominated pair with fixed ports).
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 500_000_000_000)
            let snapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.testingStatsProvider = { snapBox.withLock { $0 } }
            let rx = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(boundary: sampleBoundary, playoutRouter: router, configuration: cfg)
            defer { rx.close() }
            rx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            let firstSnap = makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true), inboundPacketsReceived: 5)
            snapBox.withLock { $0 = firstSnap }
            let firstFetch = await rx.fetchStatistics()
            XCTAssertNil(firstFetch, "First authorization must reject state == in-progress")
            XCTAssertFalse(rx.isBoundaryVerified)
            XCTAssertFalse(rx.authorization.isOpen)
            XCTAssertEqual(rx.receivedAudioPackets, 0)

            // Now authorize with state == succeeded, nominated == true.
            monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
            let okSnap = makeSnapshot(selectedPair: makePair(state: "succeeded", nominated: true), inboundPacketsReceived: 10)
            snapBox.withLock { $0 = okSnap }
            let okFetch = await rx.fetchStatistics()
            XCTAssertEqual(okFetch?.inboundAudio?.packetsReceived, 10)
            XCTAssertTrue(rx.isBoundaryVerified)
            XCTAssertTrue(rx.authorization.isOpen)

            // Steady-state consent ping (`state == "in-progress"`) on SAME epoch & SAME nominated pair via single collector
            // MUST preserve verification continuously with zero `selected: nil` dropout!
            let nilDrops = RTAtomicInt32(0)
            rx.onEvent = { ev in
                if case .transport(_, _, let sel) = ev, sel == nil {
                    nilDrops.addAndFetch(1)
                }
            }
            monoNs.withLock { $0 += 5_000_000 }
            let pingSnap = makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true), inboundPacketsReceived: 20)
            snapBox.withLock { $0 = pingSnap }
            let pingFetch = await rx.fetchStatistics()
            XCTAssertEqual(pingFetch?.inboundAudio?.packetsReceived, 20, "Steady-state consent ping on same verified pair must preserve verification")
            XCTAssertTrue(rx.isBoundaryVerified)
            XCTAssertTrue(rx.authorization.isOpen)
            XCTAssertEqual(rx.receivedAudioPackets, 20)
            XCTAssertEqual(nilDrops.load(), 0, "Consent ping must NOT emit selected: nil dropout")

            // Other non-succeeded states ("waiting", "failed", nil) on the same pair MUST still drop verification.
            for badState in ["waiting", "failed", "frozen", nil] as [String?] {
                monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                let reverifySnap = makeSnapshot(selectedPair: makePair(state: "succeeded", nominated: true), inboundPacketsReceived: 21)
                snapBox.withLock { $0 = reverifySnap }
                _ = await rx.fetchStatistics()
                XCTAssertTrue(rx.isBoundaryVerified)

                monoNs.withLock { $0 += 5_000_000 }
                let badSnap = makeSnapshot(selectedPair: makePair(state: badState, nominated: true), inboundPacketsReceived: 22)
                snapBox.withLock { $0 = badSnap }
                let res = await rx.fetchStatistics()
                XCTAssertNil(res, "State \(String(describing: badState)) must drop verification")
                XCTAssertFalse(rx.isBoundaryVerified)
            }
        }

        // 2. Never allowed after a revocation (recheckBoundary, setGate(false), ICE disconnect, pair change) or different epoch.
        do {
            let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 510_000_000_000)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            let tx = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: sampleBoundary, fanOut: fanOut, configuration: cfg)
            defer { tx.close() }
            tx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            func verifySucceeded() {
                monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "succeeded", nominated: true)))
                XCTAssertTrue(tx.isBoundaryVerified)
            }

            // (a) After recheckBoundary():
            verifySucceeded()
            monoNs.withLock { $0 += 5_000_000 }
            tx.recheckBoundary()
            await tx.flushWorkQueueForTesting()
            monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)))
            XCTAssertFalse(tx.isBoundaryVerified, "Post-recheckBoundary must require state == succeeded")

            // (b) After setGate(false) + setGate(true):
            verifySucceeded()
            monoNs.withLock { $0 += 5_000_000 }
            tx.setGate(false)
            tx.setGate(true)
            monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)))
            XCTAssertFalse(tx.isBoundaryVerified, "Post-setGate(false) must require state == succeeded")

            // (c) After ICE disconnect -> reconnect:
            verifySucceeded()
            monoNs.withLock { $0 += 5_000_000 }
            tx.injectIceConnectionStateForTesting(.disconnected)
            tx.injectIceConnectionStateForTesting(.connected)
            await tx.flushWorkQueueForTesting()
            monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)))
            XCTAssertFalse(tx.isBoundaryVerified, "Post-ICE-disconnect must require state == succeeded")

            // (d) After selected candidate pair change:
            verifySucceeded()
            monoNs.withLock { $0 += 5_000_000 }
            tx.injectSelectedPairForTesting(
                localSDP: "candidate:1 1 udp 2122260223 \(sampleBoundary.localAddress) 51000 typ host",
                remoteSDP: "candidate:2 1 udp 2122260223 \(sampleBoundary.remoteAddress) 52000 typ host"
            )
            await tx.flushWorkQueueForTesting()
            monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)))
            XCTAssertFalse(tx.isBoundaryVerified, "Post-pair-change must require state == succeeded")

            // (e) Collection token with older epoch must be rejected even if currently verified!
            verifySucceeded()
            let olderToken = StatisticsCollectionToken(
                epoch: tx.authorization.currentEpoch - 1,
                requestedAtMonotonicNs: monoNs.withLock { $0 },
                freshnessDeadlineNs: 0
            )
            let discardsBefore = tx.staleEpochDiscardCountForTesting
            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)), collection: olderToken)
            XCTAssertEqual(tx.staleEpochDiscardCountForTesting, discardsBefore + 1)
        }

        // 3. Requires nominated == true, fixed non-empty policy ports, and exact matching addresses/ports/protocols.
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 520_000_000_000)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            let rx = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(boundary: sampleBoundary, playoutRouter: router, configuration: cfg)
            defer { rx.close() }

            func resetAndVerify(
                localPorts: [UInt16] = [51_000, 51_001],
                remotePorts: [UInt16] = [52_000, 52_001],
                succeededNominated: Bool = true
            ) {
                rx.seedTransportStateForTesting(
                    hasAppliedAnswer: true,
                    iceConnected: true,
                    peerConnectionConnected: true,
                    expectedRemoteFingerprint: sampleFP,
                    delegatePair: nil,
                    expectedLocalPorts: localPorts,
                    expectedRemotePorts: remotePorts
                )
                monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                rx.evaluateBoundarySnapshotSyncForTesting(
                    makeSnapshot(selectedPair: makePair(state: "succeeded", nominated: succeededNominated))
                )
                XCTAssertTrue(rx.isBoundaryVerified)
            }

            // (a) `nominated == false` on in-progress -> drops verification.
            resetAndVerify()
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: false)))
            XCTAssertFalse(rx.isBoundaryVerified, "in-progress with nominated == false must drop verification")

            // (b) Prior succeeded pair was NOT nominated -> in-progress must NOT be accepted.
            resetAndVerify(succeededNominated: false)
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)))
            XCTAssertFalse(rx.isBoundaryVerified, "in-progress after non-nominated succeeded pair must drop verification")

            // (c) Different localPort (even within fixed policy set [51_000, 51_001]) -> drops verification!
            resetAndVerify()
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(localPort: 51_001, state: "in-progress", nominated: true)))
            XCTAssertFalse(rx.isBoundaryVerified, "in-progress with different localPort must drop verification")
            XCTAssertFalse(rx.isClosed)

            // (d) Different remotePort (even within fixed policy set [52_000, 52_001]) -> drops verification!
            resetAndVerify()
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(remotePort: 52_001, state: "in-progress", nominated: true)))
            XCTAssertFalse(rx.isBoundaryVerified, "in-progress with different remotePort must drop verification")
            XCTAssertFalse(rx.isClosed)

            // (e) Different remoteAddress (receiver authorized host 100.64.20.1, then prflx "" on same ports) -> drops verification!
            resetAndVerify()
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(remoteAddress: "", remoteType: "prflx", state: "in-progress", nominated: true)))
            XCTAssertFalse(rx.isBoundaryVerified, "in-progress with different remoteAddress must drop verification")
            XCTAssertFalse(rx.isClosed)

            // (f) Policy without fixed local ports -> drops verification!
            resetAndVerify()
            rx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil,
                expectedLocalPorts: [],
                expectedRemotePorts: [52_000]
            )
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)))
            XCTAssertFalse(rx.isBoundaryVerified, "in-progress without fixed local ports must drop verification")

            // (g) Policy without fixed remote ports -> drops verification!
            resetAndVerify()
            rx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil,
                expectedLocalPorts: [51_000],
                expectedRemotePorts: []
            )
            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true)))
            XCTAssertFalse(rx.isBoundaryVerified, "in-progress without fixed remote ports must drop verification")

            // (h) Different localProtocol ("tcp") or remoteProtocol ("tcp") or foreign address -> boundary violation closes link!
            for (label, violatingPair) in [
                ("localProtocol", makePair(localProtocol: "tcp", state: "in-progress", nominated: true)),
                ("remoteProtocol", makePair(remoteProtocol: "tcp", state: "in-progress", nominated: true)),
                ("localAddress", makePair(localAddress: "192.168.1.5", state: "in-progress", nominated: true)),
                ("remoteAddressForeign", makePair(remoteAddress: "192.168.1.9", state: "in-progress", nominated: true)),
            ] {
                let rxViol = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(boundary: sampleBoundary, playoutRouter: router, configuration: cfg)
                defer { rxViol.close() }
                rxViol.seedTransportStateForTesting(
                    hasAppliedAnswer: true,
                    iceConnected: true,
                    peerConnectionConnected: true,
                    expectedRemoteFingerprint: sampleFP,
                    delegatePair: nil
                )
                monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                rxViol.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makePair(state: "succeeded", nominated: true)))
                XCTAssertTrue(rxViol.isBoundaryVerified)
                rxViol.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: violatingPair))
                XCTAssertTrue(rxViol.isClosed, "\(label) mismatch during in-progress must close link")
                XCTAssertEqual(rxViol.boundaryViolationCount, 1, "\(label) mismatch must record boundary violation")
            }
        }

        // 4. Pair staying "in-progress" while consent really expires still revokes on disconnect and ends link with .unavailable!
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 530_000_000_000)
            let snapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.testingStatsProvider = { snapBox.withLock { $0 } }

            let rx = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(boundary: sampleBoundary, playoutRouter: router, configuration: cfg)
            defer { rx.close() }
            let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
            rx.onEvent = { ev in
                if case .closed(let reason) = ev {
                    closedReasons.withLock { $0.append(reason) }
                }
            }
            rx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            // Initial verification -> steady-state consent ping keeps verification open while ICE is connected.
            let snapInit = makeSnapshot(selectedPair: makePair(state: "succeeded", nominated: true), inboundPacketsReceived: 5)
            snapBox.withLock { $0 = snapInit }
            let initFetched = await rx.fetchStatistics()
            XCTAssertNotNil(initFetched)
            XCTAssertTrue(rx.isBoundaryVerified)

            monoNs.withLock { $0 += 5_000_000 }
            let snapPing = makeSnapshot(selectedPair: makePair(state: "in-progress", nominated: true), inboundPacketsReceived: 6)
            snapBox.withLock { $0 = snapPing }
            let pingFetched = await rx.fetchStatistics()
            XCTAssertNotNil(pingFetched)
            XCTAssertTrue(rx.isBoundaryVerified)

            // Consent stops receiving answers -> ICE transitions to `.disconnected` while candidate-pair STAYS `"in-progress"`.
            monoNs.withLock { $0 += 5_000_000_000 }
            rx.injectIceConnectionStateForTesting(.disconnected)
            await rx.flushWorkQueueForTesting()
            XCTAssertFalse(rx.isBoundaryVerified, "ICE disconnect during persistent in-progress must revoke verification")
            XCTAssertFalse(rx.authorization.isOpen)
            XCTAssertFalse(rx.isClosed, "Transient ICE disconnect does not close yet")

            // Continued stats snapshots reporting `state == "in-progress"` CANNOT re-verify (even if stats iceState lags)!
            monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
            let snapLag = makeSnapshot(iceState: "connected", selectedPair: makePair(state: "in-progress", nominated: true), inboundPacketsReceived: 7)
            snapBox.withLock { $0 = snapLag }
            let lagFetched = await rx.fetchStatistics()
            XCTAssertNil(lagFetched)
            XCTAssertFalse(rx.isBoundaryVerified)

            // Consent timer expires -> ICE transitions to `.failed` while pair is still `"in-progress"` -> closes with `.unavailable`!
            rx.injectIceConnectionStateForTesting(.failed)
            await rx.flushWorkQueueForTesting()
            XCTAssertTrue(rx.isClosed, "Consent expiry while pair stayed in-progress must close the link")
            XCTAssertEqual(closedReasons.withLock { $0 }, [.unavailable])
        }
    }

    // MARK: - Reload admitted counter after seeing deadline expiry before declaring timeout

    func testWaiterReloadsAdmittedCounterAfterDeadlineExpiryBeforeDeclaringTimeout() async throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 1444, count: 480)
        let cacheLifetimeNs: UInt64 = 60_000_000

        // Subcase A: Revocation waiter reads remaining == 1, gets descheduled past quiesceTimeoutNs
        // while the audio callback exits normally -> reloading the counter after deadline expiry
        // MUST report successful quiescence (.closed, 0 timeouts, link stays healthy and recovers!).
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 600_000_000_000)
            let timeoutReported = RTAtomicInt32(0)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.revocationQuiesceTimeoutNs = 30_000_000 // 30 ms bound
            cfg.onRevocationQuiesceTimeout = { _ in timeoutReported.addAndFetch(1) }

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: cfg
            )
            defer { sender.close() }
            let adm = FakeADMDelegate()
            guard let cap = sender.captureAdapter else { XCTFail("Expected captureAdapter"); return }
            adm.device = cap
            XCTAssertTrue(cap.initialize(with: adm))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertTrue(sender.isAudioGateOpen)

            // Pause an admitted capture callback right before deliver so admittedDeliveriesCount == 1.
            let cbEntered = DispatchSemaphore(value: 0)
            let cbRelease = DispatchSemaphore(value: 0)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                cbEntered.signal()
                _ = cbRelease.wait(timeout: .now() + .seconds(2))
            }
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(cbEntered.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertEqual(sender.authorization.admittedDeliveriesCount, 1)

            // Suspend the revocation waiter strictly AFTER reading remaining == 1 and BEFORE checking elapsed >= boundNs!
            let waiterPaused = DispatchSemaphore(value: 0)
            let waiterRelease = DispatchSemaphore(value: 0)
            let hookFiredOnce = RTAtomicInt32(0)
            sender.authorization.testingHookBetweenCountAndDeadline = {
                if hookFiredOnce.compareExchange(expected: 0, desired: 1) {
                    waiterPaused.signal()
                    _ = waiterRelease.wait(timeout: .now() + .seconds(2))
                }
            }

            monoNs.withLock { $0 += 10_000_000 }
            sender.recheckBoundary()
            XCTAssertEqual(waiterPaused.wait(timeout: .now() + .seconds(2)), .success)

            // While the waiter is descheduled, let the audio callback finish normally AND sleep PAST the 30 ms bound!
            cbRelease.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertEqual(sender.authorization.admittedDeliveriesCount, 0)
            try await Task.sleep(nanoseconds: 55_000_000) // 55 ms > 30 ms bound!

            // Resume waiter: it now sees elapsed >= 30 ms, MUST reload admittedDeliveriesCount (0), and succeed!
            waiterRelease.signal()
            await sender.flushWorkQueueForTesting()
            sender.authorization.testingHookBetweenCountAndDeadline = nil
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver(nil)

            XCTAssertFalse(sender.isClosed, "Healthy link whose callback exited during waiter scheduling pause must NOT be closed")
            XCTAssertEqual(sender.authorization.revocationState, .closed, "Must transition to .closed, not .failedClosed")
            XCTAssertFalse(sender.authorization.isPermanentlyRevoked)
            XCTAssertEqual(sender.revocationQuiesceTimeoutCount, 0)
            XCTAssertEqual(timeoutReported.load(), 0)

            // Prove link recovers cleanly on fresh verification!
            monoNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertTrue(sender.isBoundaryVerified)
            XCTAssertTrue(sender.isAudioGateOpen)
        }

        // Subcase B (negative control): if callback is STILL admitted when waiter reloads after deadline,
        // timeout MUST still be declared and fail closed!
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 610_000_000_000)
            let timeoutReported = RTAtomicInt32(0)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.revocationQuiesceTimeoutNs = 30_000_000
            cfg.onRevocationQuiesceTimeout = { _ in timeoutReported.addAndFetch(1) }

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: cfg
            )
            defer { sender.close() }
            let adm = FakeADMDelegate()
            guard let cap = sender.captureAdapter else { XCTFail("Expected captureAdapter"); return }
            adm.device = cap
            XCTAssertTrue(cap.initialize(with: adm))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))

            let cbEntered = DispatchSemaphore(value: 0)
            let cbRelease = DispatchSemaphore(value: 0)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                cbEntered.signal()
                _ = cbRelease.wait(timeout: .now() + .seconds(2))
            }
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 2)
                }
                audioDone.signal()
            }
            XCTAssertEqual(cbEntered.wait(timeout: .now() + .seconds(2)), .success)

            let waiterPaused = DispatchSemaphore(value: 0)
            let waiterRelease = DispatchSemaphore(value: 0)
            let hookFiredOnce = RTAtomicInt32(0)
            sender.authorization.testingHookBetweenCountAndDeadline = {
                if hookFiredOnce.compareExchange(expected: 0, desired: 1) {
                    waiterPaused.signal()
                    _ = waiterRelease.wait(timeout: .now() + .seconds(2))
                }
            }

            monoNs.withLock { $0 += 10_000_000 }
            sender.recheckBoundary()
            XCTAssertEqual(waiterPaused.wait(timeout: .now() + .seconds(2)), .success)
            // Do NOT release callback; sleep past 30 ms bound.
            try await Task.sleep(nanoseconds: 55_000_000)
            waiterRelease.signal()

            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline && !sender.isClosed {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertTrue(sender.isClosed)
            XCTAssertEqual(sender.authorization.revocationState, .failedClosed)
            XCTAssertEqual(sender.revocationQuiesceTimeoutCount, 1)
            XCTAssertEqual(timeoutReported.load(), 1)

            cbRelease.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            sender.authorization.testingHookBetweenCountAndDeadline = nil
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver(nil)
        }
    }

    // MARK: - recordBoundaryViolationAndClose() uses common bounded close and preserves .boundaryViolation

    func testBoundaryViolationWithStalledCallbackClosesBoundedlyAndPreservesReason() async throws {
        enum ViolationTrigger: String, CaseIterable {
            case foreignStatsPair
            case wrongRemoteCertificate
            case invalidateBoundary
            case foreignDelegatePair
        }

        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 1777, count: 480)
        let foreignPair = SelectedCandidatePairSnapshot(
            localAddress: "192.0.2.16",
            localPort: 51_000,
            localProtocol: "udp",
            localCandidateType: "host",
            localNetworkType: "unknown",
            remoteAddress: "100.64.30.1",
            remotePort: 52_999,
            remoteProtocol: "udp",
            remoteCandidateType: "host",
            state: "succeeded",
            nominated: true,
            currentRoundTripTimeMs: 4.0
        )
        let wrongFP = "FF:EE:DD:CC:BB:AA:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"

        for trigger in ViolationTrigger.allCases {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 620_000_000_000)
            let timeoutCount = RTAtomicInt32(0)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.revocationQuiesceTimeoutNs = 30_000_000 // 30 ms bounded quiescence
            cfg.onRevocationQuiesceTimeout = { _ in timeoutCount.addAndFetch(1) }

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: cfg
            )
            let adm = FakeADMDelegate()
            guard let cap = sender.captureAdapter else { XCTFail("Expected captureAdapter"); return }
            adm.device = cap
            XCTAssertTrue(cap.initialize(with: adm))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())

            let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
            sender.onEvent = { ev in
                if case .closed(let reason) = ev {
                    closedReasons.withLock { $0.append(reason) }
                }
            }

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertTrue(sender.isAudioGateOpen)

            // Stall an admitted capture callback AFTER its final authorization check!
            let cbStalled = DispatchSemaphore(value: 0)
            let cbRelease = DispatchSemaphore(value: 0)
            let lateObservedDetached = RTAtomicInt32(0)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver { [weak cap, weak sender] in
                cbStalled.signal()
                _ = cbRelease.wait(timeout: .now() + .seconds(3))
                if cap?.isDetachedForTesting == true && sender?.isClosed == true {
                    lateObservedDetached.store(1)
                }
            }
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(cbStalled.wait(timeout: .now() + .seconds(2)), .success)

            // Fire the boundary violation while the capture callback remains stalled!
            let triggerStartNs = DispatchTime.now().uptimeNanoseconds
            let triggerDone = DispatchSemaphore(value: 0)
            let statsSnap: RTCStatisticsSnapshot
            switch trigger {
            case .foreignStatsPair:
                statsSnap = makeSnapshot(selectedPair: foreignPair)
            case .wrongRemoteCertificate:
                statsSnap = makeSnapshot(selectedPair: makeMatchingPair(), remoteFP: wrongFP)
            default:
                statsSnap = makeSnapshot(selectedPair: makeMatchingPair())
            }
            DispatchQueue.global(qos: .default).async {
                switch trigger {
                case .foreignStatsPair, .wrongRemoteCertificate:
                    sender.evaluateBoundarySnapshotSyncForTesting(statsSnap)
                case .invalidateBoundary:
                    sender.invalidateBoundary()
                case .foreignDelegatePair:
                    sender.injectSelectedPairForTesting(
                        localSDP: "candidate:1 1 udp 2122260223 192.0.2.16 51000 typ host",
                        remoteSDP: "candidate:2 1 udp 2122260223 100.64.30.1 52999 typ host"
                    )
                    sender.flushWorkQueueSyncForTesting()
                }
                triggerDone.signal()
            }

            // Must finish boundedly even though the capture callback is STILL stalled!
            XCTAssertEqual(
                triggerDone.wait(timeout: .now() + .seconds(2)),
                .success,
                "\(trigger): recordBoundaryViolationAndClose() must not block indefinitely on stalled callback"
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - triggerStartNs) / 1_000_000.0
            XCTAssertLessThan(elapsedMs, 1000.0, "\(trigger): teardown took too long (\(elapsedMs) ms)")
            XCTAssertEqual(sender.closeState, .closed, "\(trigger): link must reach .closed")
            XCTAssertEqual(sender.boundaryViolationCount, 1, "\(trigger): violation counter must increment")
            XCTAssertEqual(
                closedReasons.withLock { $0 },
                [.boundaryViolation],
                "\(trigger): must preserve .boundaryViolation through timeout teardown"
            )
            XCTAssertEqual(sender.authorization.revocationState, .failedClosed)
            XCTAssertTrue(sender.authorization.isPermanentlyRevoked)
            XCTAssertEqual(timeoutCount.load(), 1)
            XCTAssertEqual(fanOut.attachedConsumerCount, 0)
            XCTAssertTrue(cap.isDetachedForTesting)
            XCTAssertFalse(cap.isRecording)

            // Now wake the stalled callback and confirm clean exit + slot reclamation!
            cbRelease.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertEqual(lateObservedDetached.load(), 1, "\(trigger): late callback must see detached adapter")
            let reclaimDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < reclaimDeadline && fanOut.abandonedSlotCountForTesting > 0 {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 0, "\(trigger): abandoned slot must reclaim")
            XCTAssertEqual(sender.authorization.admittedDeliveriesCount, 0)
        }
    }

    // MARK: - Control-side lease wait (.willStop) interrupted by abandonment with deferred release

    func testWillStopAlreadyWaitingIsInterruptedByAbandonmentWithDeferredRelease() async throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 1999, count: 480)

        // Subcase A: Admitted capture callback stalls -> `.willStop` enters gate controlQueue and begins
        // waiting for the slot lease -> link revocation times out (30 ms) -> abandonment IMMEDIATELY
        // interrupts `.willStop`, finishes teardown without waiting, and defers pointer clearing,
        // delegate release, and slot reuse until the callback actually exits.
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 630_000_000_000)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.revocationQuiesceTimeoutNs = 30_000_000 // 30 ms bound

            let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: cfg
            )
            guard let cap = sender.captureAdapter else { XCTFail("Expected captureAdapter"); return }

            weak var weakADM: FakeADMDelegate?
            do {
                let adm = FakeADMDelegate()
                weakADM = adm
                adm.device = cap
                XCTAssertTrue(cap.initialize(with: adm))
                XCTAssertTrue(cap.initializeRecording())
                XCTAssertTrue(cap.startRecording())
            }
            XCTAssertNotNil(weakADM, "Gate must retain ADM delegate while initialized")

            sender.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            sender.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertTrue(sender.isAudioGateOpen)

            // 1. Stall an admitted capture callback AFTER its final authorization read.
            let cbStalled = DispatchSemaphore(value: 0)
            let cbRelease = DispatchSemaphore(value: 0)
            cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                cbStalled.signal()
                _ = cbRelease.wait(timeout: .now() + .seconds(3))
            }
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(cbStalled.wait(timeout: .now() + .seconds(2)), .success)

            // 2. Issue `.willStop` while the callback is stalled — per R2, `.willStop` NEVER waits
            //    for stalled callbacks and completes immediately.
            let tStop0 = DispatchTime.now().uptimeNanoseconds
            fanOut.handleStreamEvent(.willStop)
            let willStopMs = Double(DispatchTime.now().uptimeNanoseconds - tStop0) / 1_000_000.0
            XCTAssertLessThan(willStopMs, 100.0, ".willStop must never block on stalled capture callbacks (took \(willStopMs) ms)")

            // 3. Trigger link revocation while the callback is STILL stalled -> teardown completes
            //    within the R2 capture revocation bound and hands slot reclamation to `reclaimQueue`.
            let revStartNs = DispatchTime.now().uptimeNanoseconds
            monoNs.withLock { $0 += 10_000_000 }
            sender.recheckBoundary()

            let closeDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < closeDeadline && !sender.isClosed {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            let closeElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - revStartNs) / 1_000_000.0
            XCTAssertTrue(sender.isClosed, "Teardown must finish promptly despite stalled callback")
            XCTAssertLessThan(closeElapsedMs, 500.0, "Revocation teardown exceeded bound (took \(closeElapsedMs) ms)")
            XCTAssertEqual(sender.closeState, .closed)
            XCTAssertEqual(sender.authorization.revocationState, .failedClosed)
            XCTAssertEqual(fanOut.attachedConsumerCount, 0)
            XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 1)

            // 4. Deferred release & non-reuse guarantees WHILE callback is STILL stalled:
            //    - Delegate MUST still be retained (not released before lease drains!).
            //    - Abandoned slot MUST NOT be reused yet (only 1 of 2 fanOut slots is free!).
            XCTAssertNotNil(weakADM, "ADM delegate must stay retained until stalled callback lease actually drains")
            let replacementA = fanOut.makeAdapter()
            XCTAssertNotNil(replacementA, "Healthy second slot should still be allocatable")
            let replacementB = fanOut.makeAdapter()
            XCTAssertNil(replacementB, "Abandoned slot must NOT be reused while stalled callback is still in flight")
            replacementA?.detach()

            // 5. Release the stalled callback -> exits cleanly, slot reclaims, delegate is released!
            cbRelease.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            let reclaimDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < reclaimDeadline
                && (fanOut.abandonedSlotCountForTesting > 0 || weakADM != nil) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 0, "Abandoned slot must reclaim once callback exits")
            XCTAssertNil(weakADM, "Deferred ADM delegate must release once callback lease drains")

            // Both slots are now reusable again!
            let r1 = fanOut.makeAdapter()
            let r2 = fanOut.makeAdapter()
            XCTAssertNotNil(r1)
            XCTAssertNotNil(r2)
            r1?.detach()
            r2?.detach()
        }

        // Subcase B: Receiver playout pull callback stalls -> RTCLink.close() completes boundedly,
        // defers delegate/block clearing until the pull exits, and releases cleanly afterward.
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 640_000_000_000)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.revocationQuiesceTimeoutNs = 30_000_000 // 30 ms bound

            let receiver = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                playoutRouter: router,
                configuration: cfg
            )
            guard let play = receiver.playoutAdapter else { XCTFail("Expected playoutAdapter"); return }

            let pullStalled = DispatchSemaphore(value: 0)
            let pullRelease = DispatchSemaphore(value: 0)
            weak var weakPlayADM: FakeADMDelegate?
            do {
                let adm = FakeADMDelegate()
                weakPlayADM = adm
                adm.device = play
                let stalledOnce = RTAtomicInt32(0)
                adm.onPlayoutPullFilled = {
                    if stalledOnce.compareExchange(expected: 0, desired: 1) {
                        pullStalled.signal()
                        _ = pullRelease.wait(timeout: .now() + .seconds(3))
                    }
                }
                XCTAssertTrue(play.initialize(with: adm))
                XCTAssertTrue(play.initializePlayout())
                XCTAssertTrue(play.startPlayout())
                XCTAssertTrue(play.prepareForDeviceCallbacks(timing: PlayoutDeviceAdapter.defaultTimerTiming))
            }
            XCTAssertNotNil(weakPlayADM)

            receiver.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            receiver.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))

            let pullDone = DispatchSemaphore(value: 0)
            let pullFmt = PlayoutDeviceAdapter.defaultTimerTiming.format
            DispatchQueue.global(qos: .default).async {
                let buf = UnsafeMutablePointer<Int16>.allocate(capacity: 960)
                defer { buf.deallocate() }
                play.playoutPull(buf, 480, pullFmt)
                pullDone.signal()
            }
            XCTAssertEqual(pullStalled.wait(timeout: .now() + .seconds(2)), .success)

            let closeStartNs = DispatchTime.now().uptimeNanoseconds
            let closeDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                receiver.close(reason: .unavailable)
                closeDone.signal()
            }
            XCTAssertEqual(
                closeDone.wait(timeout: .now() + .seconds(2)),
                .success,
                "Receiver close() must complete boundedly even while playout pull is stalled"
            )
            let closeMs = Double(DispatchTime.now().uptimeNanoseconds - closeStartNs) / 1_000_000.0
            XCTAssertLessThan(closeMs, 500.0)
            XCTAssertTrue(receiver.isClosed)
            XCTAssertNotNil(weakPlayADM, "Playout ADM delegate must stay retained while pull is still stalled")

            pullRelease.signal()
            XCTAssertEqual(pullDone.wait(timeout: .now() + .seconds(2)), .success)
            let releaseDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < releaseDeadline && weakPlayADM != nil {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertNil(weakPlayADM, "Deferred playout delegate must release once stalled pull exits")
        }
    }

    // MARK: - Per-request monotonic watchdog for missing native statistics completion

    func testMissingStatsCompletionWatchdogClosesPeerResumesWaitersAndNeverStartsSecondRequest() async throws {
        let cacheLifetimeNs: UInt64 = 60_000_000

        // Subcase A:
        // Request #1 never completes -> path change revokes authorization & marks #1 dead ->
        // verification, polling, and multiple explicit fetches queue behind #1 -> watchdog expires ->
        // peer permanently revokes & closes with `.unavailable`, ALL waiters resume with `nil`,
        // and ZERO second native request is ever issued on that peer!
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 650_000_000_000)
            let nativeRequests = RTAtomicInt32(0)
            let savedCompletion = OSAllocatedUnfairLock<(@Sendable (RTCStatisticsSnapshot?) -> Void)?>(initialState: nil)
            let req1Started = DispatchSemaphore(value: 0)

            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.statsCacheLifetimeNs = cacheLifetimeNs
            cfg.statsRequestTimeoutNs = 45_000_000 // 45 ms deterministic watchdog bound
            cfg.testingFreshnessRetryDelayMs = 2
            cfg.testingNativeStatsRequester = { _, completion in
                let count = nativeRequests.addAndFetch(1)
                if count == 1 {
                    savedCompletion.withLock { $0 = completion }
                    req1Started.signal()
                }
            }

            let rx = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                playoutRouter: router,
                configuration: cfg
            )
            defer { rx.close() }
            let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
            rx.onEvent = { ev in
                if case .closed(let reason) = ev {
                    closedReasons.withLock { $0.append(reason) }
                }
            }
            rx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            // 1. Start native stats request #1 via fetchStatistics() and NEVER complete it!
            let fetchPreRevoke = Task { await rx.fetchStatistics() }
            XCTAssertEqual(req1Started.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertEqual(nativeRequests.load(), 1)

            // 2. Path change revokes authorization and marks request #1 dead; advance past cache lifetime.
            monoNs.withLock { $0 += 10_000_000 }
            rx.recheckBoundary()
            await rx.flushWorkQueueForTesting()
            monoNs.withLock { $0 += cacheLifetimeNs + 15_000_000 }

            // 3. Pile up polling + multiple post-revocation fetchStatistics() waiters behind dead #1!
            rx.triggerPeriodicStatsPollForTesting()
            let fetchPostA = Task { await rx.fetchStatistics() }
            let fetchPostB = Task { await rx.fetchStatistics() }

            // 4. Watchdog expires at ~45 ms: peer must close with `.unavailable`, ALL 3 waiters must resume with `nil`,
            //    and ZERO second native request may ever be started!
            let resPre = await fetchPreRevoke.value
            let resPostA = await fetchPostA.value
            let resPostB = await fetchPostB.value
            XCTAssertNil(resPre, "Pre-revocation waiter must resume with nil on watchdog expiry")
            XCTAssertNil(resPostA, "Queued post-revocation waiter A must resume with nil on watchdog expiry")
            XCTAssertNil(resPostB, "Queued post-revocation waiter B must resume with nil on watchdog expiry")
            XCTAssertTrue(rx.isClosed, "Watchdog expiry must close the wedged peer")
            XCTAssertTrue(rx.authorization.isPermanentlyRevoked)
            XCTAssertEqual(closedReasons.withLock { $0 }, [.unavailable])
            XCTAssertEqual(rx.statsWatchdogTimeoutCountForTesting, 1)
            XCTAssertEqual(nativeRequests.load(), 1, "Must NEVER start a second native stats request on wedged peer")

            // Even if the missing completion eventually arrives late, it is ignored and starts nothing.
            let lateCompletion = savedCompletion.withLock { cb -> (@Sendable (RTCStatisticsSnapshot?) -> Void)? in
                let c = cb; cb = nil; return c
            }
            lateCompletion?(makeSnapshot(selectedPair: makeMatchingPair(), inboundPacketsReceived: 55))
            await rx.flushWorkQueueForTesting()
            XCTAssertEqual(nativeRequests.load(), 1)
            XCTAssertEqual(rx.receivedAudioPackets, 0)
        }

        // Subcase B: Healthy already-verified sender has a periodic poll whose completion never arrives ->
        // watchdog revokes audio authorization immediately and closes peer with `.unavailable`!
        do {
            let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 660_000_000_000)
            let nativeRequests = RTAtomicInt32(0)
            let reqStarted = DispatchSemaphore(value: 0)

            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.statsRequestTimeoutNs = 40_000_000 // 40 ms bound
            cfg.testingNativeStatsRequester = { _, _ in
                _ = nativeRequests.addAndFetch(1)
                reqStarted.signal()
                // Drop completion intentionally.
            }

            let tx = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                fanOut: fanOut,
                configuration: cfg
            )
            defer { tx.close() }
            let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
            tx.onEvent = { ev in
                if case .closed(let reason) = ev {
                    closedReasons.withLock { $0.append(reason) }
                }
            }
            tx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )
            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(selectedPair: makeMatchingPair()))
            XCTAssertTrue(tx.isBoundaryVerified)
            XCTAssertTrue(tx.authorization.isOpen)

            tx.triggerPeriodicStatsPollForTesting()
            XCTAssertEqual(reqStarted.wait(timeout: .now() + .seconds(2)), .success)
            let extraFetch = Task { await tx.fetchStatistics() }

            let extraRes = await extraFetch.value
            XCTAssertNil(extraRes)
            XCTAssertTrue(tx.isClosed)
            XCTAssertFalse(tx.authorization.isOpen)
            XCTAssertTrue(tx.authorization.isPermanentlyRevoked)
            XCTAssertEqual(closedReasons.withLock { $0 }, [.unavailable])
            XCTAssertEqual(nativeRequests.load(), 1)
        }

        // Subcase C: Keyed by requestID — normal completion cancels its watchdog, and a stale expiry
        // for requestID #1 while requestID #2 is in flight MUST NOT close the link!
        do {
            let router = PlayoutRouter()
            let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 670_000_000_000)
            let req2Started = DispatchSemaphore(value: 0)
            let req2Completion = OSAllocatedUnfairLock<(@Sendable (RTCStatisticsSnapshot?) -> Void)?>(initialState: nil)
            let goodSnap1 = makeSnapshot(selectedPair: makeMatchingPair(), inboundPacketsReceived: 11)
            let goodSnap2 = makeSnapshot(selectedPair: makeMatchingPair(), inboundPacketsReceived: 22)

            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.monotonicClockNs = { monoNs.withLock { $0 } }
            cfg.statsRequestTimeoutNs = 500_000_000 // generous 500 ms so normal requests finish before expiry
            cfg.testingNativeStatsRequester = { reqID, completion in
                if reqID == 1 {
                    DispatchQueue.global(qos: .userInitiated).async {
                        completion(goodSnap1)
                    }
                } else if reqID == 2 {
                    req2Completion.withLock { $0 = completion }
                    req2Started.signal()
                }
            }

            let rx = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                playoutRouter: router,
                configuration: cfg
            )
            defer { rx.close() }
            rx.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            // Request #1 completes cleanly and cancels its watchdog.
            let r1 = await rx.fetchStatistics()
            XCTAssertEqual(r1?.inboundAudio?.packetsReceived, 11)
            XCTAssertFalse(rx.isClosed)

            // Request #2 starts and is held; inject stale watchdog expiry for requestID == 1 -> MUST be ignored!
            let fetch2 = Task { await rx.fetchStatistics() }
            XCTAssertEqual(req2Started.wait(timeout: .now() + .seconds(2)), .success)
            rx.triggerStatsWatchdogExpiryForTesting(requestID: 1)
            XCTAssertFalse(rx.isClosed, "Stale watchdog expiry for requestID 1 must not close requestID 2")
            XCTAssertEqual(rx.statsWatchdogTimeoutCountForTesting, 0)

            // Complete request #2 cleanly -> succeeds!
            let cb2 = req2Completion.withLock { cb -> (@Sendable (RTCStatisticsSnapshot?) -> Void)? in
                let c = cb; cb = nil; return c
            }
            cb2?(goodSnap2)
            let r2 = await fetch2.value
            XCTAssertEqual(r2?.inboundAudio?.packetsReceived, 22)
            XCTAssertFalse(rx.isClosed)
            XCTAssertEqual(rx.statsWatchdogTimeoutCountForTesting, 0)
        }
    }

    // MARK: - Same-epoch sender statistics accepted while capture callback is admitted and open

    func testOrdinaryCaptureDeliveryDoesNotRejectValidSameEpochSenderStatistics() async throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 1666, count: 480)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 680_000_000_000)
        let snapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)

        var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
        cfg.monotonicClockNs = { monoNs.withLock { $0 } }
        cfg.testingStatsProvider = { snapBox.withLock { $0 } }

        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
            boundary: sampleBoundary,
            fanOut: fanOut,
            configuration: cfg
        )
        defer { sender.close() }

        let inDeliver = DispatchSemaphore(value: 0)
        let releaseDeliver = DispatchSemaphore(value: 0)
        let adm = FakeADMDelegate()
        adm.onRecordedDataEntered = {
            inDeliver.signal()
            _ = releaseDeliver.wait(timeout: .now() + .seconds(3))
        }
        guard let cap = sender.captureAdapter else { XCTFail("Expected captureAdapter"); return }
        adm.device = cap
        XCTAssertTrue(cap.initialize(with: adm))
        XCTAssertTrue(cap.initializeRecording())
        XCTAssertTrue(cap.startRecording())

        sender.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )

        // 1. Initial authorization transitions closed -> open cleanly.
        let initialSnap = makeSnapshot(timestampUs: 1_700_000_000_000_000, selectedPair: makeMatchingPair())
        snapBox.withLock { $0 = initialSnap }
        let r0 = await sender.fetchStatistics()
        XCTAssertEqual(r0?.timestampUs, 1_700_000_000_000_000)
        XCTAssertEqual(sender.authorization.revocationState, .open)
        XCTAssertTrue(sender.isAudioGateOpen)

        // 2. Hold an ordinary capture callback admitted inside deliver so admittedDeliveriesCount == 1
        //    while authorization is ALREADY open!
        let audioDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .default).async {
            samples.withUnsafeBufferPointer { buf in
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 1)
            }
            audioDone.signal()
        }
        XCTAssertEqual(inDeliver.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(sender.authorization.admittedDeliveriesCount, 1)

        // 3. Valid same-epoch statistics (both `succeeded` AND consent-ping `in-progress`) MUST succeed,
        //    NOT return nil or increment staleEpochDiscardCount!
        monoNs.withLock { $0 += 10_000_000 }
        let midDeliverSnap = makeSnapshot(timestampUs: 1_700_000_000_100_000, selectedPair: makeMatchingPair(state: "succeeded", nominated: true))
        snapBox.withLock { $0 = midDeliverSnap }
        let r1 = await sender.fetchStatistics()
        XCTAssertEqual(r1?.timestampUs, 1_700_000_000_100_000, "Same-epoch stats while already open and delivering must not be rejected")
        XCTAssertEqual(sender.lastStatistics?.timestampUs, 1_700_000_000_100_000)
        XCTAssertEqual(sender.staleEpochDiscardCountForTesting, 0)

        monoNs.withLock { $0 += 10_000_000 }
        let pingSnap = makeSnapshot(timestampUs: 1_700_000_000_200_000, selectedPair: makeMatchingPair(state: "in-progress", nominated: true))
        snapBox.withLock { $0 = pingSnap }
        let r2 = await sender.fetchStatistics()
        XCTAssertEqual(r2?.timestampUs, 1_700_000_000_200_000, "Steady-state consent ping while already open and delivering must succeed")
        XCTAssertEqual(sender.lastStatistics?.timestampUs, 1_700_000_000_200_000)
        XCTAssertEqual(sender.staleEpochDiscardCountForTesting, 0)
        XCTAssertTrue(sender.isBoundaryVerified)
        XCTAssertTrue(sender.isAudioGateOpen)

        // 4. Contrast: once revoked while that callback is STILL admitted, closed -> open transition
        //    MUST STILL reject reauthorization until admittedDeliveriesCount returns to 0!
        monoNs.withLock { $0 += 10_000_000 }
        _ = sender.authorization.beginRevocationForWorkQueue()
        monoNs.withLock { $0 += 100_000_000 }
        let closedCommit = sender.authorization.tryAuthorizeOnWorkQueue(
            collection: sender.authorization.beginStatisticsCollection()
        )
        XCTAssertEqual(closedCommit, .staleEpoch, "Closed-to-open transition must still require zero admitted callbacks")

        releaseDeliver.signal()
        XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
    }

    // MARK: - Control-channel open ordering & FIFO delivery before remote close

    private enum RecordedControlEvent: Equatable, Sendable {
        case channelOpen
        case control(Control)
        case closed(SignalFailure)
        case other(String)

        init(_ event: LinkEvent) {
            switch event {
            case .channelOpen: self = .channelOpen
            case .control(let c): self = .control(c)
            case .closed(let reason): self = .closed(reason)
            case .transport: self = .other("transport")
            case .packets: self = .other("packets")
            case .opened: self = .other("opened")
            case .created: self = .other("created")
            case .prepared: self = .other("prepared")
            case .negotiated: self = .other("negotiated")
            case .applied: self = .other("applied")
            case .answerReady: self = .other("answerReady")
            }
        }
    }

    private func makeReliableControlChannelForTesting() throws -> (LKRTCPeerConnectionFactory, LKRTCPeerConnection, LKRTCDataChannel) {
        let dummyDevice = PlayoutDeviceAdapter()
        let factory = RTCFactoryConfig.makeFactory(audioDevice: dummyDevice)
        let pcConfig = try RTCFactoryConfig.makePeerConfiguration()
        guard let pc = factory.peerConnection(with: pcConfig, constraints: RTCFactoryConfig.makeEmptyConstraints(), delegate: nil) else {
            throw SignalFailure.internalError
        }
        let dcConfig = LKRTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        dcConfig.maxRetransmits = -1
        dcConfig.maxPacketLifeTime = -1
        dcConfig.isNegotiated = false
        dcConfig.protocol = ""
        guard let dc = pc.dataChannel(forLabel: "ctl", configuration: dcConfig) else {
            pc.close()
            throw SignalFailure.internalError
        }
        return (factory, pc, dc)
    }

    func testMessageBeforeStatePublishesChannelOpenOnceBeforeControl() throws {
        let codec = ControlCodec(allowTestMessages: false)

        // Receiver: accepted incoming channel receives valid state message BEFORE `.open` state callback.
        do {
            let router = PlayoutRouter()
            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router)
            let (factory, pc, dc) = try makeReliableControlChannelForTesting()
            defer {
                receiver.close()
                dc.close(); pc.close(); withExtendedLifetime(factory) {}
            }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            receiver.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            receiver.injectIncomingDataChannelForTesting(dc)
            receiver.flushWorkQueueSyncForTesting()
            receiver.flushEventQueueSyncForTesting()
            XCTAssertEqual(recorded.withLock { $0 }, [], "Connecting channel must not emit channelOpen yet")

            let stateControl = Control.state(seq: 1, ack: 0, capture: "running", muted: false)
            let payload = try codec.encode(stateControl, direction: .initiatorToResponder)

            receiver.injectDataChannelMessageForTesting(data: payload)
            receiver.injectDataChannelStateForTesting(.open)
            receiver.flushWorkQueueSyncForTesting()
            receiver.flushEventQueueSyncForTesting()

            XCTAssertEqual(recorded.withLock { $0 }, [
                .channelOpen,
                .control(stateControl),
            ])
            XCTAssertTrue(receiver.isControlChannelOpen)
            XCTAssertFalse(receiver.isBoundaryVerified)
        }

        // Sender: locally created channel receives valid health message BEFORE `.open` state callback.
        do {
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
            defer { sender.close() }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            sender.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            let healthControl = Control.health(seq: 1, ack: 0, rx: 0, selected: false, output: false)
            let payload = try codec.encode(healthControl, direction: .responderToInitiator)

            sender.injectDataChannelMessageForTesting(data: payload)
            sender.injectDataChannelStateForTesting(.open)
            sender.flushWorkQueueSyncForTesting()
            sender.flushEventQueueSyncForTesting()

            XCTAssertEqual(recorded.withLock { $0 }, [
                .channelOpen,
                .control(healthControl),
            ])
            XCTAssertTrue(sender.isControlChannelOpen)
            XCTAssertFalse(sender.isBoundaryVerified)
            XCTAssertFalse(sender.isAudioGateOpen)
        }
    }

    func testStateBeforeMessagePublishesChannelOpenOnceBeforeControl() throws {
        let codec = ControlCodec(allowTestMessages: false)
        let router = PlayoutRouter()
        let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router)
        let (factory, pc, dc) = try makeReliableControlChannelForTesting()
        defer {
            receiver.close()
            dc.close(); pc.close(); withExtendedLifetime(factory) {}
        }

        let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
        receiver.onEvent = { ev in
            recorded.withLock { $0.append(RecordedControlEvent(ev)) }
        }

        let state1 = Control.state(seq: 1, ack: 0, capture: "running", muted: false)
        let state2 = Control.state(seq: 2, ack: 0, capture: "running", muted: true)

        receiver.injectIncomingDataChannelForTesting(dc)
        receiver.injectDataChannelStateForTesting(.open)
        receiver.injectDataChannelMessageForTesting(data: try codec.encode(state1, direction: .initiatorToResponder))
        receiver.injectDataChannelMessageForTesting(data: try codec.encode(state2, direction: .initiatorToResponder))
        receiver.flushWorkQueueSyncForTesting()
        receiver.flushEventQueueSyncForTesting()

        XCTAssertEqual(recorded.withLock { $0 }, [
            .channelOpen,
            .control(state1),
            .control(state2),
        ])
    }

    func testMessageAtOnceOnIncomingChannelDelegateRegistration() throws {
        let codec = ControlCodec(allowTestMessages: false)

        // Subcase A: queued message fires synchronously during delegate registration BEFORE initial
        // `readyState == .open` observation enqueues `.open`.
        do {
            let router = PlayoutRouter()
            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router)
            let (factory, pc, dc) = try makeReliableControlChannelForTesting()
            defer {
                receiver.close()
                dc.close(); pc.close(); withExtendedLifetime(factory) {}
            }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            receiver.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            let stateControl = Control.state(seq: 1, ack: 0, capture: "running", muted: false)
            let payload = try codec.encode(stateControl, direction: .initiatorToResponder)

            receiver.testingInitialControlChannelStateOverride = .open
            receiver.testingOnControlChannelDelegateInstalled = { channel, delegate in
                // Simulates libwebrtc `RegisterObserver -> DeliverQueuedReceivedData` firing
                // synchronously inside `channel.delegate = proxy` before `channel.readyState` is read.
                delegate.dataChannel(channel, didReceiveMessageWith: LKRTCDataBuffer(data: payload, isBinary: false))
            }

            receiver.injectIncomingDataChannelForTesting(dc)
            receiver.flushWorkQueueSyncForTesting()
            receiver.flushEventQueueSyncForTesting()

            XCTAssertEqual(recorded.withLock { $0 }, [
                .channelOpen,
                .control(stateControl),
            ])
        }

        // Subcase B: queued message fires synchronously during delegate registration and initial
        // `readyState` is ALREADY `.closed` right after registration.
        do {
            let router = PlayoutRouter()
            let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router)
            let (factory, pc, dc) = try makeReliableControlChannelForTesting()
            defer {
                receiver.close()
                dc.close(); pc.close(); withExtendedLifetime(factory) {}
            }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            receiver.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            let byeControl = Control.bye(seq: 1, reason: "stop")
            let payload = try codec.encode(byeControl, direction: .initiatorToResponder)

            receiver.testingInitialControlChannelStateOverride = .closed
            receiver.testingOnControlChannelDelegateInstalled = { channel, delegate in
                delegate.dataChannel(channel, didReceiveMessageWith: LKRTCDataBuffer(data: payload, isBinary: false))
            }

            receiver.injectIncomingDataChannelForTesting(dc)
            receiver.flushWorkQueueSyncForTesting()
            receiver.waitForCloseCompletion()
            receiver.flushEventQueueSyncForTesting()

            XCTAssertEqual(recorded.withLock { $0 }, [
                .channelOpen,
                .control(byeControl),
                .closed(.unavailable),
            ])
            XCTAssertTrue(receiver.isClosed)
        }
    }

    func testDoubleOpenPublishesChannelOpenExactlyOnce() throws {
        let codec = ControlCodec(allowTestMessages: false)
        let fanOut = CaptureFanOut(initiallyActive: true)
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
        defer { sender.close() }

        let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
        sender.onEvent = { ev in
            recorded.withLock { $0.append(RecordedControlEvent(ev)) }
        }

        let health1 = Control.health(seq: 1, ack: 0, rx: 1, selected: false, output: false)
        let health2 = Control.health(seq: 2, ack: 0, rx: 2, selected: false, output: false)

        sender.injectDataChannelStateForTesting(.open)
        sender.injectDataChannelStateForTesting(.open)
        sender.injectDataChannelMessageForTesting(data: try codec.encode(health1, direction: .responderToInitiator))
        sender.injectDataChannelStateForTesting(.open)
        sender.injectDataChannelMessageForTesting(data: try codec.encode(health2, direction: .responderToInitiator))
        sender.flushWorkQueueSyncForTesting()
        sender.flushEventQueueSyncForTesting()

        XCTAssertEqual(recorded.withLock { $0 }, [
            .channelOpen,
            .control(health1),
            .control(health2),
        ])
        XCTAssertEqual(recorded.withLock { $0.filter { $0 == .channelOpen }.count }, 1)
    }

    func testImmediateRevokedOnLocallyCreatedChannel() throws {
        let codec = ControlCodec(allowTestMessages: false)
        let fanOut = CaptureFanOut(initiallyActive: true)
        let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
        defer { sender.close() }

        let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
        sender.onEvent = { ev in
            recorded.withLock { $0.append(RecordedControlEvent(ev)) }
        }

        // Neither `.open` state nor media/transport verification has occurred on this locally created channel.
        XCTAssertFalse(sender.isControlChannelOpen)
        XCTAssertFalse(sender.isBoundaryVerified)
        XCTAssertFalse(sender.isAudioGateOpen)

        let revokedBye = Control.bye(seq: 1, reason: "revoked")
        let payload = try codec.encode(revokedBye, direction: .responderToInitiator)

        // Deliver `bye("revoked")` directly through the real LKRTCDataChannelDelegate proxy BEFORE `.open`.
        sender.injectDataChannelMessageForTesting(data: payload)
        // A subsequent `.open` callback must NOT publish a duplicate `.channelOpen`.
        sender.injectDataChannelStateForTesting(.open)
        sender.flushWorkQueueSyncForTesting()
        sender.flushEventQueueSyncForTesting()

        XCTAssertEqual(recorded.withLock { $0 }, [
            .channelOpen,
            .control(revokedBye),
        ])
        XCTAssertTrue(sender.isControlChannelOpen)
        // Media-path verification and microphone gate remain strictly independent of control-channel auth.
        XCTAssertFalse(sender.isBoundaryVerified)
        XCTAssertFalse(sender.isAudioGateOpen)
    }

    func testDecodedByeWithBlockedDeliveryWhileRemoteClosesDeliversBeforeClosed() throws {
        let codec = ControlCodec(allowTestMessages: false)
        let revokedBye = Control.bye(seq: 1, reason: "revoked")
        let lateBye = Control.bye(seq: 2, reason: "close")
        let revokedPayload = try codec.encode(revokedBye, direction: .responderToInitiator)
        let latePayload = try codec.encode(lateBye, direction: .responderToInitiator)

        enum RemoteCloseTrigger {
            case dataChannelClosed
            case iceFailed
            case peerConnectionFailed
        }

        for (openBeforeBye, trigger) in [
            (true, RemoteCloseTrigger.dataChannelClosed),
            (false, RemoteCloseTrigger.dataChannelClosed),
            (false, RemoteCloseTrigger.iceFailed),
            (true, RemoteCloseTrigger.peerConnectionFailed),
        ] {
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
            defer { sender.close() }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            sender.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            // 1. Block event delivery on `eventQueue`.
            let deliveryEntered = DispatchSemaphore(value: 0)
            let releaseDelivery = DispatchSemaphore(value: 0)
            sender.blockEventQueueForTesting(until: releaseDelivery, entered: deliveryEntered)
            XCTAssertEqual(deliveryEntered.wait(timeout: .now() + .seconds(2)), .success)

            // 2. Optionally open channel, then decode `bye("revoked")` on `workQueue` while delivery is blocked.
            if openBeforeBye {
                sender.injectDataChannelStateForTesting(.open)
            }
            sender.injectDataChannelMessageForTesting(data: revokedPayload)
            sender.flushWorkQueueSyncForTesting()
            XCTAssertEqual(recorded.withLock { $0 }, [], "Events must still be blocked on eventQueue")

            // 3. Process remote terminal closure BEFORE releasing delivery!
            switch trigger {
            case .dataChannelClosed:
                sender.injectDataChannelStateForTesting(.closed)
            case .iceFailed:
                sender.injectIceConnectionStateForTesting(.failed)
            case .peerConnectionFailed:
                sender.injectPeerConnectionStateForTesting(.failed)
            }

            // Wait until remote teardown has started (`.closing`) and finished draining `workQueue`
            // (so it is parked on `eventQueue.sync` behind the queued bye).
            let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline {
                if sender.closeState == .closing && !sender.testingHasActivePeerConnection {
                    break
                }
                usleep(1_000)
            }
            XCTAssertEqual(sender.closeState, .closing, "Remote close must have entered .closing while eventQueue is blocked")
            XCTAssertTrue(sender.authorization.isPermanentlyRevoked, "Audio authorization must revoke immediately even while control delivery drains")
            XCTAssertFalse(sender.isAudioGateOpen)

            // 4. New callbacks arriving AFTER closing started must be rejected.
            sender.injectDataChannelMessageForTesting(data: latePayload)
            sender.injectDataChannelStateForTesting(.open)

            // 5. Release event delivery and wait for teardown completion.
            releaseDelivery.signal()
            sender.waitForCloseCompletion()

            XCTAssertEqual(sender.closeState, .closed)
            XCTAssertEqual(recorded.withLock { $0 }, [
                .channelOpen,
                .control(revokedBye),
                .closed(.unavailable),
            ], "Expected FIFO delivery of channelOpen -> decoded bye -> remote closed for openBeforeBye=\(openBeforeBye) trigger=\(trigger)")
        }
    }

    func testExplicitLocalCloseAndMalformedBeforeOpenStayProtected() throws {
        let codec = ControlCodec(allowTestMessages: false)
        let revokedBye = Control.bye(seq: 1, reason: "revoked")
        let revokedPayload = try codec.encode(revokedBye, direction: .responderToInitiator)

        // Subcase A: explicit local close while decoded bye is queued on blocked eventQueue MUST suppress it.
        do {
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
            defer { sender.close() }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            sender.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            let deliveryEntered = DispatchSemaphore(value: 0)
            let releaseDelivery = DispatchSemaphore(value: 0)
            sender.blockEventQueueForTesting(until: releaseDelivery, entered: deliveryEntered)
            XCTAssertEqual(deliveryEntered.wait(timeout: .now() + .seconds(2)), .success)

            sender.injectDataChannelMessageForTesting(data: revokedPayload)
            sender.flushWorkQueueSyncForTesting()

            let localCloseDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                sender.close(reason: .cancelled)
                localCloseDone.signal()
            }
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline && sender.closeState != .closing {
                usleep(1_000)
            }
            XCTAssertEqual(sender.closeState, .closing)

            releaseDelivery.signal()
            XCTAssertEqual(localCloseDone.wait(timeout: .now() + .seconds(3)), .success)
            XCTAssertEqual(sender.closeState, .closed)
            XCTAssertEqual(recorded.withLock { $0 }, [.closed(.cancelled)], "Explicit local close must suppress queued controls")
        }

        // Subcase B: explicit local close arriving AFTER remote close began (while eventQueue is still blocked)
        // MUST suppress the queued controls so stale epochs stay protected.
        do {
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
            defer { sender.close() }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            sender.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            let deliveryEntered = DispatchSemaphore(value: 0)
            let releaseDelivery = DispatchSemaphore(value: 0)
            sender.blockEventQueueForTesting(until: releaseDelivery, entered: deliveryEntered)
            XCTAssertEqual(deliveryEntered.wait(timeout: .now() + .seconds(2)), .success)

            sender.injectDataChannelMessageForTesting(data: revokedPayload)
            sender.flushWorkQueueSyncForTesting()
            sender.injectDataChannelStateForTesting(.closed)

            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline && sender.closeState != .closing {
                usleep(1_000)
            }
            XCTAssertEqual(sender.closeState, .closing)

            // Explicit local close supersedes the pending remote control drain before delivery resumes.
            let localCloseDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                sender.close(reason: .cancelled)
                localCloseDone.signal()
            }
            let suppressDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while DispatchTime.now().uptimeNanoseconds < suppressDeadline && !sender.isControlEventDeliverySuppressedForTesting {
                usleep(1_000)
            }
            XCTAssertTrue(sender.isControlEventDeliverySuppressedForTesting)
            releaseDelivery.signal()
            XCTAssertEqual(localCloseDone.wait(timeout: .now() + .seconds(3)), .success)
            XCTAssertEqual(sender.closeState, .closed)
            let events = recorded.withLock { $0 }
            XCTAssertFalse(events.contains(.channelOpen), "Explicit local close must suppress queued channelOpen")
            XCTAssertFalse(events.contains(.control(revokedBye)), "Explicit local close must suppress queued bye")
            XCTAssertEqual(events, [.closed(.unavailable)])
        }

        // Subcase C: malformed / binary control arriving before `.open` closes `.malformed` WITHOUT `.channelOpen`.
        do {
            let fanOut = CaptureFanOut(initiallyActive: true)
            let sender = try RTCLink.makeSender(boundary: sampleBoundary, fanOut: fanOut)
            defer { sender.close() }

            let recorded = OSAllocatedUnfairLock<[RecordedControlEvent]>(initialState: [])
            sender.onEvent = { ev in
                recorded.withLock { $0.append(RecordedControlEvent(ev)) }
            }

            sender.injectDataChannelMessageForTesting(data: Data("not-valid-json".utf8), isBinary: false)
            sender.flushWorkQueueSyncForTesting()
            sender.waitForCloseCompletion()
            sender.flushEventQueueSyncForTesting()

            XCTAssertEqual(recorded.withLock { $0 }, [.closed(.malformed)])
        }
    }

    // MARK: - First-Packet Evidence

    func testFirstAudioCallbackTimestampsSeparatelyAndNeverRoutesOrEmitsPacketsWithoutVerifiedStats() async throws {
        let router = PlayoutRouter()
        let monoNs = OSAllocatedUnfairLock<UInt64>(initialState: 700_000_000_000)
        var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
        cfg.monotonicClockNs = { monoNs.withLock { $0 } }
        let mismatchPair = SelectedCandidatePairSnapshot(
            localAddress: "192.0.2.16",
            localPort: 51_000,
            localProtocol: "udp",
            localCandidateType: "host",
            localNetworkType: "ethernet",
            remoteAddress: sampleBoundary.remoteAddress,
            remotePort: 52_000,
            remoteProtocol: "udp",
            remoteCandidateType: "host",
            state: "succeeded",
            nominated: true,
            currentRoundTripTimeMs: 2.0
        )
        let mismatchSnap = makeSnapshot(
            timestampUs: 1_700_000_100_000_000,
            selectedPair: mismatchPair,
            inboundPacketsReceived: 12
        )
        cfg.testingStatsProvider = { mismatchSnap }

        let receiver = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
            boundary: sampleBoundary,
            playoutRouter: router,
            configuration: cfg
        )
        defer { receiver.close() }

        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let milestones = OSAllocatedUnfairLock<[RTCLinkMilestone]>(initialState: [])
        let closedExp = expectation(description: "mismatched boundary closes link")
        receiver.onEvent = { ev in
            switch ev {
            case .packets(let n): events.withLock { $0.append("packets:\(n)") }
            case .closed(let reason):
                events.withLock { $0.append("closed:\(reason)") }
                closedExp.fulfill()
            default: break
            }
        }
        receiver.testingOnMilestone = { m, _ in
            milestones.withLock { $0.append(m) }
        }

        // Before PeerConnection is connected: raw callback timestamps separately, emits ZERO packets, does NOT verify.
        receiver.injectFirstAudioPacketReceivedForTesting()
        receiver.flushWorkQueueSyncForTesting()
        receiver.flushEventQueueSyncForTesting()

        XCTAssertEqual(receiver.firstAudioPacketCallbackMonotonicNsForTesting, 700_000_000_000)
        XCTAssertEqual(milestones.withLock { $0 }, [.firstAudioRtpReceived])
        XCTAssertEqual(receiver.receivedAudioPackets, 0)
        XCTAssertFalse(receiver.isBoundaryVerified)
        XCTAssertFalse(receiver.authorization.isOpen)
        XCTAssertEqual(events.withLock { $0 }, [])

        // Even once PeerConnection connects and stats reports positive packets on a MISMATCHED boundary,
        // existing boundary checks reject and close `.boundaryViolation` with ZERO `.packets` emitted.
        receiver.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil
        )
        receiver.injectFirstAudioPacketReceivedForTesting()
        await fulfillment(of: [closedExp], timeout: 3.0)
        receiver.waitForCloseCompletion()

        XCTAssertTrue(receiver.isClosed)
        XCTAssertEqual(receiver.receivedAudioPackets, 0)
        XCTAssertFalse(events.withLock { $0.contains { $0.hasPrefix("packets:") } })
        XCTAssertEqual(events.withLock { $0 }, ["closed:boundaryViolation"])
    }

    func testFirstAudioCallbackZeroPacketCacheHitSchedulesExactlyOneFreshCollectionAfterCacheLifetime() async throws {
        // Part A: Immediate collection triggered by first-audio hits cached zero-packet report;
        // ONE fresh collection fires right after cache lifetime and delivers positive packets.
        do {
            let router = PlayoutRouter()
            let requestTimes = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
            let responseIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
            let goodPair = makeMatchingPair()
            let cachedZeroSnap = makeSnapshot(
                timestampUs: 1_700_000_200_000_000,
                selectedPair: goodPair,
                inboundPacketsReceived: 0
            )
            let freshPositiveSnap = makeSnapshot(
                timestampUs: 1_700_000_200_065_000,
                selectedPair: goodPair,
                inboundPacketsReceived: 3
            )

            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.statsCacheLifetimeNs = 60_000_000
            cfg.testingNativeStatsRequester = { _, complete in
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let idx = responseIndex.withLock { i -> Int in
                    i += 1
                    return i
                }
                requestTimes.withLock { $0.append(nowNs) }
                let snap = (idx <= 2) ? cachedZeroSnap : freshPositiveSnap
                DispatchQueue.global(qos: .userInitiated).async {
                    complete(snap)
                }
            }

            let receiver = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                playoutRouter: router,
                configuration: cfg
            )
            defer { receiver.close() }

            let packetsDelivered = expectation(description: "first positive packets delivered by post-cache retry")
            let packetValues = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
            let milestones = OSAllocatedUnfairLock<[RTCLinkMilestone]>(initialState: [])
            receiver.onEvent = { ev in
                if case .packets(let rx) = ev {
                    packetValues.withLock { $0.append(rx) }
                    packetsDelivered.fulfill()
                }
            }
            receiver.testingOnMilestone = { m, _ in
                milestones.withLock { $0.append(m) }
            }

            receiver.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            // 1. Initial verification collection (#1) verifies boundary with 0 packets and seeds cache origin.
            let initial = await receiver.fetchStatistics()
            XCTAssertEqual(initial?.inboundAudio?.packetsReceived, 0)
            XCTAssertTrue(receiver.isBoundaryVerified)
            XCTAssertEqual(receiver.receivedAudioPackets, 0)
            XCTAssertEqual(receiver.firstAudioPacketRetryCountForTesting, 0)

            // 2. 15 ms later (inside 60 ms cache lifetime), first-audio callback fires -> collection #2 returns cached 0.
            try await Task.sleep(nanoseconds: 15_000_000)
            receiver.injectFirstAudioPacketReceivedForTesting()

            // 3. Collection #3 fires automatically right after remaining cache lifetime (~45 ms) and delivers 3 packets.
            await fulfillment(of: [packetsDelivered], timeout: 2.0)
            receiver.flushWorkQueueSyncForTesting()
            receiver.flushEventQueueSyncForTesting()

            XCTAssertEqual(packetValues.withLock { $0 }, [3])
            XCTAssertEqual(receiver.receivedAudioPackets, 3)
            XCTAssertEqual(receiver.firstAudioPacketRetryCountForTesting, 1)
            XCTAssertEqual(receiver.statisticsQueryCountForTesting, 3)
            let recordedMilestones = milestones.withLock { $0 }
            XCTAssertTrue(recordedMilestones.contains(.firstAudioRtpReceived))
            XCTAssertTrue(recordedMilestones.contains(.firstPositivePackets))
            let times = requestTimes.withLock { $0 }
            XCTAssertEqual(times.count, 3)
            if times.count == 3 {
                let elapsedSinceCacheSeedMs = Double(times[2] - times[0]) / 1_000_000.0
                XCTAssertGreaterThanOrEqual(elapsedSinceCacheSeedMs, 55.0, "Retry must wait past cache lifetime")
                XCTAssertLessThan(elapsedSinceCacheSeedMs, 200.0, "Retry must fire promptly after cache lifetime, not wait 250 ms")
            }
        }

        // Part B: If the single post-cache retry STILL returns zero packets, no further retries are scheduled.
        do {
            let router = PlayoutRouter()
            let goodPair = makeMatchingPair()
            let zeroSnap = makeSnapshot(
                timestampUs: 1_700_000_300_000_000,
                selectedPair: goodPair,
                inboundPacketsReceived: 0
            )
            let thirdComplete = expectation(description: "single post-cache retry ran")
            let countLock = OSAllocatedUnfairLock<Int>(initialState: 0)

            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.statsCacheLifetimeNs = 30_000_000
            cfg.testingNativeStatsRequester = { _, complete in
                let n = countLock.withLock { c -> Int in c += 1; return c }
                DispatchQueue.global(qos: .userInitiated).async {
                    complete(zeroSnap)
                    if n == 3 { thirdComplete.fulfill() }
                }
            }

            let receiver = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                playoutRouter: router,
                configuration: cfg
            )
            defer { receiver.close() }
            receiver.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            _ = await receiver.fetchStatistics() // #1
            receiver.injectFirstAudioPacketReceivedForTesting() // #2 -> schedules #3
            await fulfillment(of: [thirdComplete], timeout: 2.0)

            // Wait another 100 ms (> 3x cache lifetime) and verify NO 4th poll is scheduled!
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(receiver.statisticsQueryCountForTesting, 3, "At most one fresh post-cache retry may be scheduled")
            XCTAssertEqual(receiver.firstAudioPacketRetryCountForTesting, 1)
            XCTAssertEqual(receiver.receivedAudioPackets, 0)
        }
    }

    func testFirstAudioCallbackRetryStopsWhenAdvancingVerifiedCountArrivesAndImmediatePositiveNeedsNoRetry() async throws {
        let goodPair = makeMatchingPair()

        // Subcase A: advancing verified packet count arrives before retry timer fires -> timer is cancelled.
        do {
            let router = PlayoutRouter()
            let zeroSnap = makeSnapshot(timestampUs: 1_700_000_400_000_000, selectedPair: goodPair, inboundPacketsReceived: 0)
            let posSnap = makeSnapshot(timestampUs: 1_700_000_400_010_000, selectedPair: goodPair, inboundPacketsReceived: 4)
            let usePositive = OSAllocatedUnfairLock<Bool>(initialState: false)
            let secondDone = expectation(description: "first-audio immediate poll completed")
            let countLock = OSAllocatedUnfairLock<Int>(initialState: 0)

            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.statsCacheLifetimeNs = 120_000_000 // Long enough to race a manual positive fetch before timer fires
            cfg.testingNativeStatsRequester = { _, complete in
                let n = countLock.withLock { c -> Int in c += 1; return c }
                let snap = usePositive.withLock { $0 } ? posSnap : zeroSnap
                DispatchQueue.global(qos: .userInitiated).async {
                    complete(snap)
                    if n == 2 { secondDone.fulfill() }
                }
            }

            let receiver = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                playoutRouter: router,
                configuration: cfg
            )
            defer { receiver.close() }
            receiver.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            _ = await receiver.fetchStatistics() // #1 (verified, 0 packets)
            receiver.injectFirstAudioPacketReceivedForTesting() // #2 (0 packets -> arms 120 ms retry timer)
            await fulfillment(of: [secondDone], timeout: 2.0)
            receiver.flushWorkQueueSyncForTesting()
            XCTAssertEqual(receiver.firstAudioPacketRetryCountForTesting, 1)

            // Deliver an advancing verified packet count BEFORE the 120 ms timer fires.
            usePositive.withLock { $0 = true }
            let fetched = await receiver.fetchStatistics() // #3 (4 packets -> cancels retry timer!)
            XCTAssertEqual(fetched?.inboundAudio?.packetsReceived, 4)
            XCTAssertEqual(receiver.receivedAudioPackets, 4)

            // Wait past the 120 ms window and assert NO 4th poll ever ran.
            try await Task.sleep(nanoseconds: 180_000_000)
            XCTAssertEqual(receiver.statisticsQueryCountForTesting, 3, "Additional polling must stop once advancing verified count arrives")
        }

        // Subcase B: immediate collection already shows positive packets -> zero retries scheduled.
        do {
            let router = PlayoutRouter()
            let posSnap = makeSnapshot(timestampUs: 1_700_000_500_000_000, selectedPair: goodPair, inboundPacketsReceived: 2)
            var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StaticBoundaryChecker(valid: true))
            cfg.statsCacheLifetimeNs = 30_000_000
            cfg.testingStatsProvider = { posSnap }

            let receiver = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
                boundary: sampleBoundary,
                playoutRouter: router,
                configuration: cfg
            )
            defer { receiver.close() }
            receiver.seedTransportStateForTesting(
                hasAppliedAnswer: true,
                iceConnected: true,
                peerConnectionConnected: true,
                expectedRemoteFingerprint: sampleFP,
                delegatePair: nil
            )

            let packetsExp = expectation(description: "immediate positive packets emitted")
            receiver.onEvent = { ev in
                if case .packets(let rx) = ev, rx == 2 { packetsExp.fulfill() }
            }
            receiver.injectFirstAudioPacketReceivedForTesting()
            await fulfillment(of: [packetsExp], timeout: 2.0)

            try await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(receiver.firstAudioPacketRetryCountForTesting, 0)
            XCTAssertEqual(receiver.statisticsQueryCountForTesting, 1)
            XCTAssertEqual(receiver.receivedAudioPackets, 2)
        }
    }
}
