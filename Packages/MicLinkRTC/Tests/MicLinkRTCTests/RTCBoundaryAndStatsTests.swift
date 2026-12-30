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

        let receiver = try RTCLink.makeReceiver(boundary: sampleBoundary, playoutRouter: router, configuration: config)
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
}
