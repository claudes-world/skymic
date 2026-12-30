// SPDX-License-Identifier: MIT

import AudioToolbox
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

/// Deterministic SplitMix64 PRNG so every interleaving in the 20,000-iteration stress test is reproducible.
private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) != 0
    }
}

private struct StressBoundaryChecker: BoundaryInterfaceChecking {
    let valid: Bool
    func verify(localAddress: String, interfaceIndex: UInt32) -> Bool { valid }
}

/// Lightweight coalescing native stats double for the 20,000-interleaving stress test.
/// Models WebRTC's `RTCStatsCollector::GetStatsReport` coalescing into an outstanding collection.
private final class StressCoalescingNativeStats: @unchecked Sendable {
    private struct State {
        var currentSnapshot: RTCStatisticsSnapshot?
        var holdRemaining: Int = 0
        var totalNativeRequests: Int = 0
        var coalescedOverlapCount: Int = 0
        var activeNativeCount: Int = 0
        var maxConcurrentNative: Int = 0
        var activeCollectionSnapshot: RTCStatisticsSnapshot?
        var activeCallbacks: [@Sendable (RTCStatisticsSnapshot?) -> Void] = []
        var startedCount: Int = 0
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let startedSemaphore = DispatchSemaphore(value: 0)

    func setSnapshot(_ snap: RTCStatisticsSnapshot?) {
        lock.withLock { $0.currentSnapshot = snap }
    }

    func holdNextCollections(_ count: Int) {
        lock.withLock { $0.holdRemaining = count }
    }

    var totalNativeRequests: Int { lock.withLock { $0.totalNativeRequests } }
    var coalescedOverlapCount: Int { lock.withLock { $0.coalescedOverlapCount } }
    var maxConcurrentNative: Int { lock.withLock { $0.maxConcurrentNative } }

    func waitForCollectionStart(timeoutSeconds: Double = 2.0) -> Bool {
        startedSemaphore.wait(timeout: .now() + timeoutSeconds) == .success
    }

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
                state.coalescedOverlapCount += 1
                state.activeCallbacks.append(completion)
                return nil
            }
            let captured = state.currentSnapshot
            state.startedCount += 1
            if state.holdRemaining > 0 {
                state.holdRemaining -= 1
                state.activeCollectionSnapshot = captured
                state.activeCallbacks = [completion]
                startedSemaphore.signal()
                return nil
            }
            state.activeNativeCount = max(0, state.activeNativeCount - 1)
            return (captured, [completion])
        }
        if let immediate {
            DispatchQueue.global(qos: .default).async {
                for cb in immediate.1 {
                    cb(immediate.0)
                }
            }
        }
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
        DispatchQueue.global(qos: .default).async {
            for cb in batch.1 {
                cb(batch.0)
            }
        }
    }
}

/// 20,000 random interleavings across `RTCLink`, `LinkAudioAuthorization`, `CaptureFanOut`,
/// `CaptureDeviceAdapter`, `CaptureAudioGate`, `PlayoutRouter`, and `PlayoutDeviceAdapter`
/// with deterministic test-controlled suspension points.
///
/// Invariants asserted across all 20,000 interleavings:
/// 1. Zero non-zero samples leave in either direction (sender capture OR receiver device playout)
///    while authorization is closed or changes mid-pull.
/// 2. Capture and playout both come back cleanly after a legitimate fresh verification.
/// 3. Everything is released at the end (weak references nil, zero attached capture slots,
///    zero routed playout adapters, zero lingering drain threads).
final class RTCLinkInterleavingStressTests: XCTestCase {
    private let sampleBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.20.1", index: 11)
    private let sampleFP = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"
    private let wrongFP  = "FF:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"

    private let fmtIn48 = PCMFormat(sampleRate: 48_000, channels: 1)
    private let fmtIn44 = PCMFormat(sampleRate: 44_100, channels: 1)
    private let fmtOut48 = PCMFormat(sampleRate: 48_000, channels: 2)

    private func makeGoodSenderPair() -> SelectedCandidatePairSnapshot {
        SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "vpn",
            remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
            remoteCandidateType: "host", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
        )
    }

    private func makeGoodReceiverPrflxPair() -> SelectedCandidatePairSnapshot {
        SelectedCandidatePairSnapshot(
            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "vpn",
            remoteAddress: "", remotePort: 52_000, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 2.0
        )
    }

    private func makeForeignPair() -> SelectedCandidatePairSnapshot {
        SelectedCandidatePairSnapshot(
            localAddress: "192.0.2.16", localPort: 51_000, localProtocol: "udp",
            localCandidateType: "host", localNetworkType: "unknown",
            remoteAddress: "100.64.30.1", remotePort: 52_999, remoteProtocol: "udp",
            remoteCandidateType: "prflx", state: "succeeded", nominated: true, currentRoundTripTimeMs: 9.0
        )
    }

    private func makeSnapshot(
        timestampUs: Double,
        pair: SelectedCandidatePairSnapshot?,
        iceState: String = "connected",
        dtlsState: String = "connected",
        remoteFP: String? = nil,
        rxPackets: UInt64? = nil
    ) -> RTCStatisticsSnapshot {
        let inbound: AudioInboundStats? = rxPackets.map { pkts in
            AudioInboundStats(
                packetsReceived: pkts, packetsLost: 0, packetsDiscarded: 0, bytesReceived: pkts * 80,
                jitterMs: 1.0, jitterBufferDelaySeconds: 0.02, jitterBufferEmittedCount: pkts,
                jitterBufferTargetDelaySeconds: 0.02, jitterBufferMinimumDelaySeconds: 0.01,
                concealedSamples: 0, silentConcealedSamples: 0, totalSamplesReceived: pkts * 960,
                totalSamplesDurationSeconds: Double(pkts) * 0.02, fecPacketsReceived: 0,
                fecPacketsDiscarded: 0, audioLevel: 0.2, codecID: nil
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

    private func makeSenderLink(
        fanOut: CaptureFanOut,
        clockNs: OSAllocatedUnfairLock<UInt64>,
        requireExplicitGate: Bool = false,
        quiesceTimeoutNs: UInt64 = LinkAudioAuthorization.defaultRevocationQuiesceTimeoutNs,
        statsRequestTimeoutNs: UInt64 = RTCLink.defaultStatsRequestTimeoutNs,
        onQuiesceTimeout: (@Sendable (RevocationQuiesceResult) -> Void)? = nil,
        onRecordedDataEntered: (@Sendable () -> Void)? = nil,
        statsProvider: (@Sendable () -> RTCStatisticsSnapshot?)? = nil,
        nativeStatsRequester: (@Sendable (UInt64, @escaping @Sendable (RTCStatisticsSnapshot?) -> Void) -> Void)? = nil
    ) throws -> (link: RTCLink, adm: FakeADMDelegate) {
        var cfg = RTCLinkConfiguration(
            requireExplicitGate: requireExplicitGate,
            statsPollIntervalMs: 0,
            interfaceChecker: StressBoundaryChecker(valid: true)
        )
        cfg.monotonicClockNs = { clockNs.withLock { $0 } }
        cfg.revocationQuiesceTimeoutNs = quiesceTimeoutNs
        cfg.statsRequestTimeoutNs = statsRequestTimeoutNs
        cfg.onRevocationQuiesceTimeout = onQuiesceTimeout
        cfg.testingFreshnessRetryDelayMs = 2
        cfg.testingStatsProvider = statsProvider
        cfg.testingNativeStatsRequester = nativeStatsRequester

        let link = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
            boundary: sampleBoundary,
            fanOut: fanOut,
            configuration: cfg
        )
        let adm = FakeADMDelegate()
        adm.onRecordedDataEntered = onRecordedDataEntered
        guard let cap = link.captureAdapter else { throw SignalFailure.internalError }
        adm.device = cap
        guard cap.initialize(with: adm), cap.initializeRecording(), cap.startRecording() else {
            link.close()
            throw SignalFailure.internalError
        }
        link.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil,
            expectedLocalPorts: [51_000],
            expectedRemotePorts: [52_000]
        )
        return (link, adm)
    }

    private func makeReceiverLink(
        router: PlayoutRouter,
        clockNs: OSAllocatedUnfairLock<UInt64>,
        quiesceTimeoutNs: UInt64 = LinkAudioAuthorization.defaultRevocationQuiesceTimeoutNs,
        statsRequestTimeoutNs: UInt64 = RTCLink.defaultStatsRequestTimeoutNs,
        onPlayoutPullFilled: (@Sendable () -> Void)? = nil,
        statsProvider: (@Sendable () -> RTCStatisticsSnapshot?)? = nil,
        nativeStatsRequester: (@Sendable (UInt64, @escaping @Sendable (RTCStatisticsSnapshot?) -> Void) -> Void)? = nil
    ) throws -> (link: RTCLink, adm: FakeADMDelegate) {
        var cfg = RTCLinkConfiguration(
            statsPollIntervalMs: 0,
            interfaceChecker: StressBoundaryChecker(valid: true)
        )
        cfg.monotonicClockNs = { clockNs.withLock { $0 } }
        cfg.revocationQuiesceTimeoutNs = quiesceTimeoutNs
        cfg.statsRequestTimeoutNs = statsRequestTimeoutNs
        cfg.testingFreshnessRetryDelayMs = 2
        cfg.testingStatsProvider = statsProvider
        cfg.testingNativeStatsRequester = nativeStatsRequester

        let link = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
            boundary: sampleBoundary,
            playoutRouter: router,
            configuration: cfg
        )
        let adm = FakeADMDelegate()
        adm.onPlayoutPullFilled = onPlayoutPullFilled
        guard let play = link.playoutAdapter else { throw SignalFailure.internalError }
        adm.device = play
        guard play.initialize(with: adm),
              play.initializePlayout(),
              play.startPlayout(),
              play.prepareForDeviceCallbacks(timing: StreamTiming(fmtOut48, buffer: 0.01, latency: 0)) else {
            link.close()
            throw SignalFailure.internalError
        }
        link.seedTransportStateForTesting(
            hasAppliedAnswer: true,
            iceConnected: true,
            peerConnectionConnected: true,
            expectedRemoteFingerprint: sampleFP,
            delegatePair: nil,
            expectedLocalPorts: [51_000],
            expectedRemotePorts: [52_000]
        )
        return (link, adm)
    }

    func test20000RandomInterleavingsAcrossAllConcurrencyPaths() throws {
        let totalIterations = 20_000
        let t0 = DispatchTime.now().uptimeNanoseconds

        var rng = SeededRNG(seed: 0x2026_1230_F1A7_BEEF)
        let workerA = DispatchQueue(label: "Stress.WorkerA", attributes: .concurrent)
        let workerB = DispatchQueue(label: "Stress.WorkerB", attributes: .concurrent)

        let inSamples = [Int16](repeating: 2468, count: 512)
        let outSampleCount = 480 * fmtOut48.channels
        let outBuf = UnsafeMutablePointer<Int16>.allocate(capacity: outSampleCount)
        defer { outBuf.deallocate() }

        let frameSizes = [128, 192, 256, 320, 384, 480, 512]
        let goodTxPair = makeGoodSenderPair()
        let goodRxPair = makeGoodReceiverPrflxPair()
        let foreignPair = makeForeignPair()

        var countsByTemplate = [Int](repeating: 0, count: 15)
        var totalCaptureVerifiedDeliveries: Int64 = 0
        var totalPlayoutVerifiedPulls: Int64 = 0
        var totalClosedProbesChecked: Int64 = 0
        var totalCaptureQuiesceTimeoutsVerified: Int64 = 0
        var totalStalledCollectionsVerified: Int64 = 0
        var totalRecheckVsPollingVerified: Int64 = 0
        var totalConsentPingAndOpenStatsVerified: Int64 = 0
        var totalBoundaryViolationStalledVerified: Int64 = 0
        var totalWillStopAbandonmentVerified: Int64 = 0
        var totalStatsWatchdogExpiryVerified: Int64 = 0
        var totalDeadlineReloadSavedVerified: Int64 = 0
        var totalWeakRefsVerifiedNil = 0
        let boundaryCopy = sampleBoundary
        let fmtIn48Local = fmtIn48

        @inline(__always)
        func assertOutBufAllZero(_ context: String) {
            for k in 0..<outSampleCount {
                if outBuf[k] != 0 {
                    XCTFail("Non-zero sample \(outBuf[k]) leaked from receiver playout while closed/changed (\(context))")
                    return
                }
            }
        }

        @inline(__always)
        func assertOutBufNonZero(_ context: String) {
            XCTAssertEqual(outBuf[0], 1234, "Expected non-zero playout audio after legitimate verification (\(context))")
            XCTAssertEqual(outBuf[outSampleCount - 1], 1234, "Expected full non-zero buffer (\(context))")
        }

        @inline(__always)
        @Sendable
        func deliverCapture(_ fanOut: CaptureFanOut, format: PCMFormat, frames: Int) {
            inSamples.withUnsafeBufferPointer { buf in
                fanOut.deliver(samples: buf.baseAddress!, frames: frames, format: format, hostTime: 1)
            }
        }

        for i in 0..<totalIterations {
            let template = rng.nextInt(upperBound: 15)
            countsByTemplate[template] += 1
            let frames = frameSizes[rng.nextInt(upperBound: frameSizes.count)]
            let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: UInt64(100_000_000_000 + i * 1_000_000_000))
            let cacheLifetimeNs = LinkAudioAuthorization.defaultStatsCacheLifetimeNs
            let wallTsUs: Double = 1_700_000_000_000_000

            weak var weakSender: RTCLink?
            weak var weakReceiver: RTCLink?
            weak var weakAuthTx: LinkAudioAuthorization?
            weak var weakAuthRx: LinkAudioAuthorization?
            weak var weakCap: CaptureDeviceAdapter?
            weak var weakPlay: PlayoutDeviceAdapter?

            let fanOut = CaptureFanOut(
                initialTiming: StreamTiming(fmtIn48, buffer: 0.01, latency: 0),
                initiallyActive: true
            )
            let router = PlayoutRouter()

            try autoreleasepool {
                switch template {
                case 0:
                    // Template 0: Monotonic freshness without wall-clock time!
                    // Outstanding collections discarded across revocation, pre-cache-expiry rejected even on
                    // +1h forward system clock jump, post-cache-expiry accepted even on -24h backward system clock jump.
                    let rxSnapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
                    let (tx, admTx) = try makeSenderLink(fanOut: fanOut, clockNs: clockNs)
                    let (rx, _) = try makeReceiverLink(router: router, clockNs: clockNs, statsProvider: { rxSnapBox.withLock { $0 } })
                    weakSender = tx; weakReceiver = rx
                    weakAuthTx = tx.authorization; weakAuthRx = rx.authorization
                    weakCap = tx.captureAdapter; weakPlay = rx.playoutAdapter
                    defer { tx.close(); rx.close() }

                    // Closed before initial verify -> ZERO samples leave either direction!
                    let before0 = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: fmtIn48, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), before0, "iter \(i): capture leaked before verify")
                    memset(outBuf, 0x33, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufAllZero("iter \(i) pre-verify")
                    totalClosedProbesChecked += 2

                    // Legitimate verify
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)
                    XCTAssertTrue(rx.authorization.isOpen)

                    let outstandingTx = tx.authorization.beginStatisticsCollection()
                    let outstandingRx = rx.authorization.beginStatisticsCollection()

                    // Revoke via random cause: path change, ICE disconnect, or pair change!
                    let revTimeNs = clockNs.withLock { $0 += 10_000_000; return $0 }
                    let cause = rng.nextInt(upperBound: 3)
                    if cause == 0 {
                        tx.recheckBoundary()
                        rx.recheckBoundary()
                    } else if cause == 1 {
                        tx.injectIceConnectionStateForTesting(.disconnected)
                        rx.injectIceConnectionStateForTesting(.disconnected)
                    } else {
                        tx.injectSelectedPairForTesting(
                            localSDP: "candidate:1 1 udp 2122260223 \(sampleBoundary.localAddress) 51000 typ host",
                            remoteSDP: "candidate:2 1 udp 2122260223 \(sampleBoundary.remoteAddress) 52000 typ host"
                        )
                        rx.injectSelectedPairForTesting(
                            localSDP: "candidate:1 1 udp 2122260223 \(sampleBoundary.localAddress) 51000 typ host",
                            remoteSDP: "candidate:2 1 udp 1853628159 redacted-ip.invalid 52000 typ prflx"
                        )
                    }

                    // Synchronously closed IMMEDIATELY before workQueue drains!
                    XCTAssertFalse(tx.authorization.isOpen, "iter \(i): tx auth still open after revoke")
                    XCTAssertFalse(rx.authorization.isOpen, "iter \(i): rx auth still open after revoke")

                    // Inject outstanding pre-revocation collection AND pre-cache-expiry collection in NEW epoch,
                    // WITH system wall clock jumped FORWARD by +1 hour (must have ZERO effect)!
                    let jumpWallForward = wallTsUs + 3_600_000_000
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpWallForward, pair: goodTxPair), collection: outstandingTx)
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpWallForward, pair: goodRxPair), collection: outstandingRx)

                    let preExpiryOffset: UInt64 = rng.nextBool() ? (cacheLifetimeNs - 1) : cacheLifetimeNs
                    clockNs.withLock { $0 = revTimeNs + preExpiryOffset }
                    let preExpiryTxSnap = makeSnapshot(timestampUs: jumpWallForward, pair: goodTxPair)
                    let preExpiryRxSnap = makeSnapshot(timestampUs: jumpWallForward, pair: goodRxPair, rxPackets: 99)
                    tx.evaluateBoundarySnapshotSyncForTesting(preExpiryTxSnap)
                    rx.evaluateBoundarySnapshotSyncForTesting(preExpiryRxSnap)

                    // Also verify public fetchStatistics() returns nil when pre-cache-expiry rejects the snapshot!
                    if (i & 3) == 0 {
                        rxSnapBox.withLock { $0 = preExpiryRxSnap }
                        let fetchDone = DispatchSemaphore(value: 0)
                        let gotNil = RTAtomicInt32(0)
                        Task {
                            let res = await rx.fetchStatistics()
                            if res == nil { gotNil.store(1) }
                            fetchDone.signal()
                        }
                        XCTAssertEqual(fetchDone.wait(timeout: .now() + .seconds(10)), .success)
                        XCTAssertEqual(gotNil.load(), 1, "iter \(i): fetchStatistics() must return nil during monotonic cache window")
                        XCTAssertEqual(rx.receivedAudioPackets, 0)
                    }

                    if cause == 1 {
                        // Also prove fresh post-cache-expiry stats CANNOT override delegate ICE disconnect!
                        clockNs.withLock { $0 = revTimeNs + cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpWallForward, pair: goodTxPair))
                        rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpWallForward, pair: goodRxPair))
                        XCTAssertFalse(tx.isICEConnectedForTesting, "iter \(i): stats overwrote tx delegate ICE")
                        XCTAssertFalse(rx.isICEConnectedForTesting, "iter \(i): stats overwrote rx delegate ICE")
                    }

                    // While closed, ZERO samples leave in either direction!
                    let beforeClosed = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: fmtIn48, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeClosed, "iter \(i): capture leaked on stale/cached report")
                    memset(outBuf, 0x77, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufAllZero("iter \(i) after stale/cached report")
                    totalClosedProbesChecked += 2

                    // Now legitimately restore ICE (if dropped) and advance monotonic clock strictly past cache lifetime
                    // (exact deadline + 1 ns!) WITH extreme BACKWARD system wall-clock jump (-24h or 1_000 us) -> BOTH MUST come back!
                    if cause == 1 {
                        tx.injectIceConnectionStateForTesting(.connected)
                        rx.injectIceConnectionStateForTesting(.connected)
                    }
                    let exactReadyNs = max(tx.authorization.freshnessDeadlineNs, rx.authorization.freshnessDeadlineNs) + 1
                    clockNs.withLock { $0 = max($0, exactReadyNs) }
                    let jumpWallBackward: Double = rng.nextBool() ? (wallTsUs - 86_400_000_000) : 1_000.0
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpWallBackward, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpWallBackward, pair: goodRxPair))
                    XCTAssertTrue(tx.isAudioGateOpen, "iter \(i): tx capture did not come back after backward wall-clock jump")
                    XCTAssertTrue(rx.authorization.isOpen, "iter \(i): rx playout did not come back after backward wall-clock jump")

                    let beforeOpen = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: fmtIn48, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeOpen + 1, "iter \(i): capture did not deliver after verify")
                    memset(outBuf, 0, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufNonZero("iter \(i) post-verify recovery")
                    totalCaptureVerifiedDeliveries += 1
                    totalPlayoutVerifiedPulls += 1

                case 1:
                    // Template 1: Unified stats path (periodic & public) — mismatch closes BEFORE publishing packets!
                    let badSnapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
                    let (rx, _) = try makeReceiverLink(router: router, clockNs: clockNs, statsProvider: { badSnapBox.withLock { $0 } })
                    weakReceiver = rx; weakAuthRx = rx.authorization; weakPlay = rx.playoutAdapter
                    defer { rx.close() }

                    let emittedPackets = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
                    rx.onEvent = { ev in
                        if case .packets(let n) = ev {
                            emittedPackets.withLock { $0.append(n) }
                        }
                    }

                    // First legitimate verify + 5 packets
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair, rxPackets: 5))
                    XCTAssertEqual(rx.receivedAudioPackets, 5)

                    // Next fresh snapshot has mismatch (foreign pair OR wrong cert) AND advancing rxPackets = 77!
                    clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                    let useWrongCert = rng.nextBool()
                    let badSnap = makeSnapshot(
                        timestampUs: wallTsUs + 10_000,
                        pair: useWrongCert ? goodRxPair : foreignPair,
                        remoteFP: useWrongCert ? wrongFP : sampleFP,
                        rxPackets: 77
                    )
                    badSnapBox.withLock { $0 = badSnap }

                    let pathChoice = rng.nextInt(upperBound: 3)
                    if pathChoice == 0 {
                        // Direct unified workQueue path.
                        rx.processStatisticsSnapshotForTesting(badSnap)
                    } else if pathChoice == 1 {
                        // Periodic poll path.
                        rx.triggerPeriodicStatsPollForTesting()
                        let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
                        while DispatchTime.now().uptimeNanoseconds < deadline && !rx.isClosed {
                            sched_yield()
                        }
                    } else {
                        // Public async `fetchStatistics()` path!
                        let fetchDone = DispatchSemaphore(value: 0)
                        let fetchedNil = RTAtomicInt32(0)
                        Task {
                            let res = await rx.fetchStatistics()
                            if res == nil { fetchedNil.store(1) }
                            fetchDone.signal()
                        }
                        XCTAssertEqual(fetchDone.wait(timeout: .now() + .seconds(10)), .success)
                        XCTAssertEqual(fetchedNil.load(), 1, "iter \(i): public fetchStatistics must close & return nil on mismatch")
                    }

                    XCTAssertTrue(rx.isClosed, "iter \(i): mismatching stats must close link")
                    XCTAssertEqual(rx.boundaryViolationCount, 1)
                    XCTAssertEqual(rx.receivedAudioPackets, 5, "iter \(i): packet progress published on mismatching stats!")
                    XCTAssertFalse(emittedPackets.withLock { $0.contains(77) }, "iter \(i): .packets(77) emitted on mismatch!")
                    memset(outBuf, 0x44, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufAllZero("iter \(i) after stats mismatch")
                    totalClosedProbesChecked += 1

                case 2:
                    // Template 2: Atomic gate close (intent+seq+word in one critical section)
                    // AND pending opens before a close are dead even if they reach workQueue first!
                    let (tx, admTx) = try makeSenderLink(fanOut: fanOut, clockNs: clockNs, requireExplicitGate: true)
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = tx.captureAdapter
                    defer { tx.close() }

                    let subcase = rng.nextInt(upperBound: 3)
                    if subcase == 0 {
                        // Subcase 0: Suspended older open/close vs newer opposite completing first!
                        let staleOpenFirst = rng.nextBool()
                        let enteredHook = DispatchSemaphore(value: 0)
                        let releaseHook = DispatchSemaphore(value: 0)
                        tx.authorization.testingHookBeforeApplyExternalGate = { seq, _ in
                            if seq == 1 {
                                enteredHook.signal()
                                _ = releaseHook.wait(timeout: .now() + .seconds(10))
                            }
                        }

                        let g = DispatchGroup()
                        g.enter()
                        workerA.async {
                            tx.setGate(staleOpenFirst) // seq 1, suspends!
                            g.leave()
                        }
                        XCTAssertEqual(enteredHook.wait(timeout: .now() + .seconds(10)), .success)

                        clockNs.withLock { $0 += 10_000_000 }
                        tx.setGate(!staleOpenFirst) // seq 2 completes first!

                        releaseHook.signal()
                        XCTAssertEqual(g.wait(timeout: .now() + .seconds(10)), .success)
                        tx.authorization.testingHookBeforeApplyExternalGate = nil

                        let expectedIntent = !staleOpenFirst
                        XCTAssertEqual(tx.authorization.isExternalGateEnabled, expectedIntent, "iter \(i): stale external gate overwrote newer intent!")

                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                        XCTAssertTrue(tx.isBoundaryVerified)
                        XCTAssertEqual(tx.isAudioGateOpen, expectedIntent, "iter \(i): audio gate disagreed with winning external intent!")

                        let before = admTx.deliveredCallbacks.load()
                        deliverCapture(fanOut, format: fmtIn48, frames: frames)
                        if expectedIntent {
                            XCTAssertEqual(admTx.deliveredCallbacks.load(), before + 1)
                            totalCaptureVerifiedDeliveries += 1
                        } else {
                            XCTAssertEqual(admTx.deliveredCallbacks.load(), before, "iter \(i): capture leaked against closed external gate!")
                            totalClosedProbesChecked += 1
                            tx.setGate(true)
                            XCTAssertTrue(tx.isAudioGateOpen)
                            deliverCapture(fanOut, format: fmtIn48, frames: frames)
                            XCTAssertEqual(admTx.deliveredCallbacks.load(), before + 1, "iter \(i): capture did not return after setGate(true)")
                            totalCaptureVerifiedDeliveries += 1
                        }
                    } else if subcase == 1 {
                        // Subcase 1: Close suspends BEFORE workQueue; fresh post-cache-expiry
                        // statistics processed in that interval MUST NOT reopen audio!
                        tx.setGate(true) // seq 1
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                        XCTAssertTrue(tx.isAudioGateOpen)

                        let closePaused = DispatchSemaphore(value: 0)
                        let releaseClose = DispatchSemaphore(value: 0)
                        tx.authorization.testingHookBeforeApplyExternalGate = { seq, open in
                            if !open && seq == 2 {
                                closePaused.signal()
                                _ = releaseClose.wait(timeout: .now() + .seconds(10))
                            }
                        }
                        let gClose = DispatchGroup()
                        gClose.enter()
                        workerA.async {
                            tx.setGate(false) // seq 2
                            gClose.leave()
                        }
                        XCTAssertEqual(closePaused.wait(timeout: .now() + .seconds(10)), .success)

                        // Close has NOT reached workQueue yet, yet intent MUST already be false!
                        XCTAssertFalse(tx.authorization.isExternalGateEnabled, "iter \(i): close failed to set intent=false atomically")
                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                        XCTAssertFalse(tx.isAudioGateOpen, "iter \(i): fresh stats reopened audio before close reached workQueue!")

                        let beforeClosed = admTx.deliveredCallbacks.load()
                        deliverCapture(fanOut, format: fmtIn48, frames: frames)
                        XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeClosed, "iter \(i): capture leaked during suspended close")
                        totalClosedProbesChecked += 1

                        releaseClose.signal()
                        XCTAssertEqual(gClose.wait(timeout: .now() + .seconds(10)), .success)
                        tx.authorization.testingHookBeforeApplyExternalGate = nil

                        tx.setGate(true)
                        XCTAssertTrue(tx.isAudioGateOpen)
                        deliverCapture(fanOut, format: fmtIn48, frames: frames)
                        XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeClosed + 1)
                        totalCaptureVerifiedDeliveries += 1
                    } else {
                        // Subcase 2: Pending open (seq 1) reaches workQueue BEFORE suspended close (seq 2) ->
                        // pending open MUST BE DEAD!
                        let openPaused = DispatchSemaphore(value: 0)
                        let releaseOpen = DispatchSemaphore(value: 0)
                        let closePaused = DispatchSemaphore(value: 0)
                        let releaseClose = DispatchSemaphore(value: 0)
                        tx.authorization.testingHookBeforeApplyExternalGate = { seq, open in
                            if open && seq == 1 {
                                openPaused.signal()
                                _ = releaseOpen.wait(timeout: .now() + .seconds(10))
                            } else if !open && seq == 2 {
                                closePaused.signal()
                                _ = releaseClose.wait(timeout: .now() + .seconds(10))
                            }
                        }
                        let gOpen = DispatchGroup()
                        let gClose = DispatchGroup()
                        gOpen.enter()
                        workerA.async {
                            tx.setGate(true) // seq 1
                            gOpen.leave()
                        }
                        XCTAssertEqual(openPaused.wait(timeout: .now() + .seconds(10)), .success)

                        gClose.enter()
                        workerB.async {
                            tx.setGate(false) // seq 2
                            gClose.leave()
                        }
                        XCTAssertEqual(closePaused.wait(timeout: .now() + .seconds(10)), .success)

                        // Resume seq 1 (older pending open) FIRST and wait for it to run on workQueue while seq 2 is STILL paused!
                        releaseOpen.signal()
                        XCTAssertEqual(gOpen.wait(timeout: .now() + .seconds(10)), .success)

                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                        XCTAssertFalse(tx.authorization.isExternalGateEnabled, "iter \(i): pending open before close revived intent!")
                        XCTAssertFalse(tx.isAudioGateOpen, "iter \(i): pending open before close opened audio!")

                        let beforeClosed = admTx.deliveredCallbacks.load()
                        deliverCapture(fanOut, format: fmtIn48, frames: frames)
                        XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeClosed, "iter \(i): capture leaked after dead pending open")
                        totalClosedProbesChecked += 1

                        releaseClose.signal()
                        XCTAssertEqual(gClose.wait(timeout: .now() + .seconds(10)), .success)
                        tx.authorization.testingHookBeforeApplyExternalGate = nil

                        tx.setGate(true)
                        XCTAssertTrue(tx.isAudioGateOpen)
                        deliverCapture(fanOut, format: fmtIn48, frames: frames)
                        XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeClosed + 1)
                        totalCaptureVerifiedDeliveries += 1
                    }

                case 3:
                    // Template 3: Receiver mid-pull revocation / ABA / mid-pull open with controlled suspension!
                    let midAction = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
                    let (rx, _) = try makeReceiverLink(router: router, clockNs: clockNs, onPlayoutPullFilled: {
                        if let fn = midAction.withLock({ $0 }) { fn() }
                    })
                    weakReceiver = rx; weakAuthRx = rx.authorization; weakPlay = rx.playoutAdapter
                    defer { rx.close() }

                    // Verify legitimately first.
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    XCTAssertTrue(rx.authorization.isOpen)

                    let variant = rng.nextInt(upperBound: 4)
                    if variant == 0 {
                        // Open before pull -> revoked MID-PULL!
                        midAction.withLock {
                            $0 = {
                                clockNs.withLock { $0 += 10_000_000 }
                                _ = rx.authorization.revoke()
                            }
                        }
                    } else if variant == 1 {
                        // Open before pull (epoch E) -> revoked to E+1 AND immediately re-opened at E+1 MID-PULL (ABA)!
                        midAction.withLock {
                            $0 = {
                                clockNs.withLock { $0 += 10_000_000 }
                                _ = rx.authorization.revoke()
                                clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                                _ = rx.authorization.tryAuthorizeOnWorkQueue(collection: rx.authorization.beginStatisticsCollection())
                            }
                        }
                    } else if variant == 2 {
                        // Closed before pull -> opened MID-PULL!
                        clockNs.withLock { $0 += 10_000_000 }
                        _ = rx.authorization.revoke()
                        midAction.withLock {
                            $0 = {
                                clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                                _ = rx.authorization.tryAuthorizeOnWorkQueue(collection: rx.authorization.beginStatisticsCollection())
                            }
                        }
                    } else {
                        // Open before pull -> recheckBoundary() MID-PULL!
                        midAction.withLock {
                            $0 = {
                                clockNs.withLock { $0 += 10_000_000 }
                                rx.recheckBoundary()
                            }
                        }
                    }

                    memset(outBuf, 0, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    midAction.withLock { $0 = nil }
                    assertOutBufAllZero("iter \(i) mid-pull variant \(variant)")
                    totalClosedProbesChecked += 1

                    // Legitimate fresh verification after monotonic cache lifetime brings playout right back!
                    clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    XCTAssertTrue(rx.authorization.isOpen)
                    memset(outBuf, 0, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufNonZero("iter \(i) recovery after mid-pull variant \(variant)")
                    totalPlayoutVerifiedPulls += 1

                case 4:
                    // Template 4: Concurrent multi-threaded close() with teardown suspension + reentrant callback close!
                    let (tx, admTx) = try makeSenderLink(fanOut: fanOut, clockNs: clockNs)
                    let (rx, _) = try makeReceiverLink(router: router, clockNs: clockNs)
                    weakSender = tx; weakReceiver = rx
                    weakAuthTx = tx.authorization; weakAuthRx = rx.authorization
                    weakCap = tx.captureAdapter; weakPlay = rx.playoutAdapter

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))

                    // Reentrant close from `.closed` callback must never deadlock.
                    tx.onEvent = { [weak tx] ev in
                        if case .closed = ev {
                            tx?.close(reason: .cancelled)
                        }
                    }
                    rx.onEvent = { [weak rx] ev in
                        if case .closed = ev {
                            rx?.close(reason: .cancelled)
                        }
                    }

                    let enteredClosing = DispatchSemaphore(value: 0)
                    let releaseClosing = DispatchSemaphore(value: 0)
                    tx.testingHookDuringTeardownBeforeFinish = {
                        enteredClosing.signal()
                        _ = releaseClosing.wait(timeout: .now() + .seconds(10))
                    }

                    let c1Done = DispatchSemaphore(value: 0)
                    workerA.async {
                        tx.close(reason: .cancelled)
                        c1Done.signal()
                    }
                    XCTAssertEqual(enteredClosing.wait(timeout: .now() + .seconds(10)), .success)

                    // While `.closing`: audio is synchronously revoked, `isClosed == false`, concurrent callers MUST wait!
                    XCTAssertEqual(tx.closeState, .closing)
                    XCTAssertFalse(tx.isClosed)
                    XCTAssertFalse(tx.authorization.isOpen)
                    let beforeTx = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: fmtIn48, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeTx, "iter \(i): capture leaked during .closing")
                    totalClosedProbesChecked += 1

                    let otherReturned = RTAtomicInt32(0)
                    let othersGroup = DispatchGroup()
                    for _ in 0..<2 {
                        othersGroup.enter()
                        workerB.async {
                            tx.close(reason: .unavailable)
                            otherReturned.addAndFetch(1)
                            othersGroup.leave()
                        }
                    }
                    // Yield briefly to let workerB threads enter close() and block on shared completionGroup.
                    for _ in 0..<2 { sched_yield() }
                    XCTAssertEqual(otherReturned.load(), 0, "iter \(i): concurrent close() returned before teardown finished!")

                    releaseClosing.signal()
                    XCTAssertEqual(c1Done.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(othersGroup.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(tx.closeState, .closed)
                    XCTAssertEqual(fanOut.attachedConsumerCount, 0)

                    // Concurrent multi-thread close on receiver with teardown suspension verifying synchronous playout revocation!
                    let rxEnteredClosing = DispatchSemaphore(value: 0)
                    let rxReleaseClosing = DispatchSemaphore(value: 0)
                    rx.testingHookDuringTeardownBeforeFinish = {
                        rxEnteredClosing.signal()
                        _ = rxReleaseClosing.wait(timeout: .now() + .seconds(10))
                    }
                    let rxC1 = DispatchSemaphore(value: 0)
                    workerA.async { rx.close(reason: .cancelled); rxC1.signal() }
                    XCTAssertEqual(rxEnteredClosing.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(rx.closeState, .closing)
                    XCTAssertFalse(rx.authorization.isOpen, "iter \(i): rx auth must be revoked synchronously during .closing")
                    memset(outBuf, 0x22, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufAllZero("iter \(i) during rx .closing")
                    totalClosedProbesChecked += 1

                    let rxOtherReturned = RTAtomicInt32(0)
                    let rxCloseGroup = DispatchGroup()
                    for _ in 0..<2 {
                        rxCloseGroup.enter()
                        workerB.async {
                            rx.close(reason: .cancelled)
                            rxOtherReturned.addAndFetch(1)
                            rxCloseGroup.leave()
                        }
                    }
                    for _ in 0..<2 { sched_yield() }
                    XCTAssertEqual(rxOtherReturned.load(), 0, "iter \(i): concurrent rx close() returned before teardown finished!")
                    rxReleaseClosing.signal()
                    XCTAssertEqual(rxC1.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(rxCloseGroup.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(rx.closeState, .closed)

                case 5:
                    // Template 5: Attach concurrent with stream restart (controlled suspension before publish)!
                    let startInactive = rng.nextBool()
                    let restartFanOut = CaptureFanOut(
                        initialTiming: StreamTiming(fmtIn48, buffer: 0.01, latency: 0),
                        initiallyActive: !startInactive
                    )
                    let targetFmt = rng.nextBool() ? fmtIn44 : fmtIn48
                    let newTiming = StreamTiming(targetFmt, buffer: Double(frames) / targetFmt.sampleRate, latency: 0.005)

                    let pausedBeforePublish = DispatchSemaphore(value: 0)
                    let resumePublish = DispatchSemaphore(value: 0)
                    restartFanOut.testingHookAfterBindBeforePublish = {
                        pausedBeforePublish.signal()
                        _ = resumePublish.wait(timeout: .now() + .seconds(10))
                    }

                    let attachedBox = OSAllocatedUnfairLock<RTCLink?>(initialState: nil)
                    let attachDone = DispatchSemaphore(value: 0)
                    workerA.async {
                        var cfg = RTCLinkConfiguration(statsPollIntervalMs: 0, interfaceChecker: StressBoundaryChecker(valid: true))
                        cfg.monotonicClockNs = { clockNs.withLock { $0 } }
                        let link = try? RTCLink.makeSenderWithoutPeerConnectionForTesting(
                            boundary: boundaryCopy,
                            fanOut: restartFanOut,
                            configuration: cfg
                        )
                        attachedBox.withLock { $0 = link }
                        attachDone.signal()
                    }

                    XCTAssertEqual(pausedBeforePublish.wait(timeout: .now() + .seconds(10)), .success)
                    // Run stream stop/start while attach is suspended between bindSlot and publish!
                    if !startInactive {
                        restartFanOut.handleStreamEvent(.willStop)
                    }
                    restartFanOut.handleStreamEvent(.willStart(newTiming, onDevice: true))
                    resumePublish.signal()
                    XCTAssertEqual(attachDone.wait(timeout: .now() + .seconds(10)), .success)
                    restartFanOut.testingHookAfterBindBeforePublish = nil

                    guard let tx = attachedBox.withLock({ $0 }), let cap = tx.captureAdapter else {
                        XCTFail("iter \(i): attach returned nil")
                        return
                    }
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = cap
                    defer { tx.close() }

                    let adm = FakeADMDelegate(); adm.device = cap
                    XCTAssertTrue(cap.initialize(with: adm))
                    XCTAssertTrue(cap.initializeRecording())
                    XCTAssertTrue(cap.startRecording())
                    tx.seedTransportStateForTesting(
                        hasAppliedAnswer: true, iceConnected: true, peerConnectionConnected: true,
                        expectedRemoteFingerprint: sampleFP, delegatePair: nil
                    )

                    // Must have reconciled newTiming & streamActive=true — verify and assert capture delivers!
                    XCTAssertEqual(cap.deviceInputSampleRate, targetFmt.sampleRate, "iter \(i): stale timing after attach+restart race")
                    XCTAssertTrue(cap.gate.isStreamActiveForTesting, "iter \(i): stale inactive stream after attach+restart race")

                    // Closed before verify -> 0 callbacks!
                    deliverCapture(restartFanOut, format: targetFmt, frames: frames)
                    XCTAssertEqual(adm.deliveredCallbacks.load(), 0, "iter \(i): capture leaked before verify")
                    totalClosedProbesChecked += 1

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen, "iter \(i): capture gate did not open after attach+restart+verify")
                    deliverCapture(restartFanOut, format: targetFmt, frames: frames)
                    XCTAssertEqual(adm.deliveredCallbacks.load(), 1, "iter \(i): capture stayed silent after attach+restart race!")
                    totalCaptureVerifiedDeliveries += 1

                case 6:
                    // Template 6: Capture path double full-word read,
                    // `.closedDraining` blocking reopen, and callback stalled AFTER final auth read beyond
                    // quiesce bound -> fails closed for good with adapter detached on late wakeup!
                    let captureAction = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
                    let timeoutObserved = RTAtomicInt32(0)
                    let testBoundExceeded = (rng.nextInt(upperBound: 20) == 0)
                    let qTimeoutNs: UInt64 = testBoundExceeded ? 2_000_000 : 10_000_000_000
                    let (tx, admTx) = try makeSenderLink(
                        fanOut: fanOut,
                        clockNs: clockNs,
                        quiesceTimeoutNs: qTimeoutNs,
                        onQuiesceTimeout: { _ in timeoutObserved.addAndFetch(1) },
                        onRecordedDataEntered: {
                            if let fn = captureAction.withLock({ $0 }) { fn() }
                        }
                    )
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = tx.captureAdapter
                    defer { tx.close() }

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)

                    let variant = testBoundExceeded ? 3 : rng.nextInt(upperBound: 3)
                    if variant == 0 || variant == 1 {
                        // Variant 0: revoked while audio callback suspended between first read/buffer-build and second full-word read!
                        // Variant 1: revoked AND immediately re-opened at a new epoch (ABA) while suspended before second full-word read!
                        let paused = DispatchSemaphore(value: 0)
                        let resume = DispatchSemaphore(value: 0)
                        tx.captureAdapter!.setTestingHookBeforeDeliveryRecheck {
                            paused.signal()
                            _ = resume.wait(timeout: .now() + .seconds(10))
                        }

                        let audioDone = DispatchSemaphore(value: 0)
                        workerA.async {
                            deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                            audioDone.signal()
                        }
                        XCTAssertEqual(paused.wait(timeout: .now() + .seconds(10)), .success)

                        clockNs.withLock { $0 += 10_000_000 }
                        let revCause = rng.nextInt(upperBound: 3)
                        if revCause == 0 {
                            tx.recheckBoundary()
                        } else if revCause == 1 {
                            tx.setGate(false)
                        } else {
                            _ = tx.authorization.revoke()
                        }
                        if variant == 1 {
                            // ABA: reopen at a new epoch before callback resumes!
                            if revCause == 1 { tx.setGate(true) }
                            clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                            XCTAssertTrue(tx.isAudioGateOpen)
                        }

                        resume.signal()
                        XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(10)), .success)
                        tx.captureAdapter!.setTestingHookBeforeDeliveryRecheck(nil)
                        XCTAssertEqual(admTx.deliveredCallbacks.load(), 0, "iter \(i): capture callback delivered after pre-delivery revoke/ABA (variant \(variant))!")
                        totalClosedProbesChecked += 1
                    } else if variant == 2 {
                        // Variant 2: admitted callback executing -> `.closedDraining` blocks reopen AND transition
                        // waits until admitted callback ends before reporting complete!
                        let inDeliver = DispatchSemaphore(value: 0)
                        let releaseDeliver = DispatchSemaphore(value: 0)
                        let pauseAfterRead = rng.nextBool()
                        if pauseAfterRead {
                            tx.captureAdapter!.setTestingHookAfterFinalAuthReadBeforeDeliver {
                                inDeliver.signal()
                                _ = releaseDeliver.wait(timeout: .now() + .seconds(10))
                            }
                        } else {
                            captureAction.withLock {
                                $0 = {
                                    inDeliver.signal()
                                    _ = releaseDeliver.wait(timeout: .now() + .seconds(10))
                                }
                            }
                        }

                        let audioDone = DispatchSemaphore(value: 0)
                        workerA.async {
                            deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                            audioDone.signal()
                        }
                        XCTAssertEqual(inDeliver.wait(timeout: .now() + .seconds(10)), .success)

                        let revokeFinished = RTAtomicInt32(0)
                        let revokeDone = DispatchSemaphore(value: 0)
                        let revCause = rng.nextInt(upperBound: 3)
                        workerB.async {
                            clockNs.withLock { $0 += 10_000_000 }
                            if revCause == 0 {
                                tx.recheckBoundary()
                                // `recheckBoundary()` runs quiescence on workQueue; wait for workQueue transition completion.
                                tx.flushWorkQueueSyncForTesting()
                            } else if revCause == 1 {
                                tx.setGate(false)
                            } else {
                                _ = tx.authorization.revoke()
                            }
                            revokeFinished.store(1)
                            revokeDone.signal()
                        }

                        // Yield while admitted delivery is still running: must stay `.closedDraining`,
                        // refuse reauthorization, and NOT complete revocation early!
                        let drainWaitStart = DispatchTime.now().uptimeNanoseconds
                        while tx.authorization.revocationState != .closedDraining
                            && (DispatchTime.now().uptimeNanoseconds - drainWaitStart) < 500_000_000 {
                            sched_yield()
                        }
                        XCTAssertEqual(tx.authorization.revocationState, .closedDraining, "iter \(i): expected .closedDraining while admitted callback active")
                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        let attemptWhileDraining = tx.authorization.tryAuthorizeOnWorkQueue(
                            collection: tx.authorization.beginStatisticsCollection()
                        )
                        XCTAssertNotEqual(attemptWhileDraining, .authorized(newlyVerified: true, opened: true), "iter \(i): reopened while .closedDraining!")
                        XCTAssertFalse(tx.authorization.isOpen, "iter \(i): auth open while .closedDraining!")
                        for _ in 0..<2 { sched_yield() }
                        XCTAssertEqual(revokeFinished.load(), 0, "iter \(i): revocation declared complete while admitted delivery was still running!")

                        releaseDeliver.signal()
                        XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(10)), .success)
                        XCTAssertEqual(revokeDone.wait(timeout: .now() + .seconds(10)), .success)
                        if pauseAfterRead {
                            tx.captureAdapter!.setTestingHookAfterFinalAuthReadBeforeDeliver(nil)
                        } else {
                            captureAction.withLock { $0 = nil }
                        }
                        XCTAssertEqual(tx.authorization.revocationState, .closed, "iter \(i): expected .closed after admitted callback ended")
                        XCTAssertEqual(tx.revocationQuiesceTimeoutCount, 0)
                        XCTAssertEqual(admTx.deliveredCallbacks.load(), 1)
                    } else {
                        // Variant 3: callback stalled AFTER final authorization read beyond
                        // bound (2 ms) -> link fails closed FOR GOOD, cannot reopen, late wakeup finds adapter detached!
                        let cap = tx.captureAdapter!
                        let closedEmitted = RTAtomicInt32(0)
                        let nilEmitted = RTAtomicInt32(0)
                        tx.onEvent = { ev in
                            switch ev {
                            case .closed(.unavailable):
                                closedEmitted.addAndFetch(1)
                            case .transport(_, _, let sel) where sel == nil:
                                nilEmitted.addAndFetch(1)
                            default:
                                break
                            }
                        }

                        let inStuck = DispatchSemaphore(value: 0)
                        let releaseStuck = DispatchSemaphore(value: 0)
                        let lateObservedDetached = RTAtomicInt32(0)
                        cap.setTestingHookAfterFinalAuthReadBeforeDeliver { [weak cap, weak tx, weak fanOut] in
                            inStuck.signal()
                            _ = releaseStuck.wait(timeout: .now() + .seconds(10))
                            if cap?.isDetachedForTesting == true
                                && cap?.isRecording == false
                                && tx?.isClosed == true
                                && fanOut?.attachedConsumerCount == 0 {
                                lateObservedDetached.store(1)
                            }
                        }
                        let audioDone = DispatchSemaphore(value: 0)
                        workerA.async {
                            deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                            audioDone.signal()
                        }
                        XCTAssertEqual(inStuck.wait(timeout: .now() + .seconds(10)), .success)

                        clockNs.withLock { $0 += 10_000_000 }
                        let revCause = rng.nextInt(upperBound: 5)
                        let trigDone = DispatchSemaphore(value: 0)
                        workerB.async {
                            switch revCause {
                            case 0: tx.recheckBoundary()
                            case 1: tx.setGate(false)
                            case 2: tx.injectIceConnectionStateForTesting(.disconnected)
                            case 3: tx.injectPeerConnectionStateForTesting(.disconnected)
                            default:
                                tx.injectSelectedPairForTesting(
                                    localSDP: "candidate:1 1 udp 2122260223 \(boundaryCopy.localAddress) 51000 typ host",
                                    remoteSDP: "candidate:2 1 udp 2122260223 \(boundaryCopy.remoteAddress) 52000 typ host"
                                )
                            }
                            trigDone.signal()
                        }

                        let closeDeadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
                        while DispatchTime.now().uptimeNanoseconds < closeDeadline && !tx.isClosed {
                            usleep(200)
                        }
                        XCTAssertEqual(trigDone.wait(timeout: .now() + .seconds(10)), .success)
                        XCTAssertTrue(tx.isClosed, "iter \(i): link must fail closed after quiesce bound (cause=\(revCause))")
                        XCTAssertEqual(tx.closeState, .closed)
                        XCTAssertEqual(tx.authorization.revocationState, .failedClosed)
                        XCTAssertTrue(tx.authorization.isPermanentlyRevoked)
                        XCTAssertEqual(tx.revocationQuiesceTimeoutCount, 1)
                        XCTAssertEqual(timeoutObserved.load(), 1)
                        XCTAssertEqual(closedEmitted.load(), 1, "iter \(i): fail-closed must report .closed(.unavailable)")
                        XCTAssertEqual(nilEmitted.load(), 0, "iter \(i): failed quiescence must not emit recoverable selected: nil")
                        XCTAssertEqual(fanOut.attachedConsumerCount, 0)
                        XCTAssertTrue(cap.isDetachedForTesting)
                        XCTAssertFalse(cap.isRecording)

                        // Must NEVER reopen after failing closed!
                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.setGate(true)
                        XCTAssertEqual(
                            tx.authorization.tryAuthorizeOnWorkQueue(collection: tx.authorization.beginStatisticsCollection()),
                            .permanentlyClosed,
                            "iter \(i): failed-closed link reopened!"
                        )
                        totalCaptureQuiesceTimeoutsVerified += 1

                        // Wake late callback: must find adapter already detached from anything that could send!
                        releaseStuck.signal()
                        XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(10)), .success)
                        XCTAssertEqual(lateObservedDetached.load(), 1, "iter \(i): late callback did not find adapter detached!")
                        let reclaimDeadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
                        while DispatchTime.now().uptimeNanoseconds < reclaimDeadline && fanOut.abandonedSlotCountForTesting > 0 {
                            sched_yield()
                        }
                        XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 0, "iter \(i): abandoned slot leaked")
                        XCTAssertEqual(tx.authorization.admittedDeliveriesCount, 0)
                    }

                    // Legitimate recovery brings capture right back cleanly for non-timeout variants!
                    if variant != 3 {
                        tx.setGate(true)
                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                        XCTAssertTrue(tx.isAudioGateOpen, "iter \(i): capture gate did not recover")
                        let beforeRec = admTx.deliveredCallbacks.load()
                        deliverCapture(fanOut, format: fmtIn48, frames: frames)
                        XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeRec + 1)
                        totalCaptureVerifiedDeliveries += 1
                    }

                case 8:
                    // Template 8: Stalled statistics collection across revocation & > 60 ms
                    // with WebRTC-style coalescing collector! Verification, polling, and fetchStatistics() must
                    // all serialize through the single per-peer collector, drain and drop the dead collection,
                    // and ONLY THEN issue the fresh native request.
                    let coalescer = StressCoalescingNativeStats()
                    let (rx, _) = try makeReceiverLink(
                        router: router,
                        clockNs: clockNs,
                        nativeStatsRequester: { reqID, completion in
                            coalescer.request(reqID, completion: completion)
                        }
                    )
                    weakReceiver = rx; weakAuthRx = rx.authorization; weakPlay = rx.playoutAdapter
                    defer { rx.close() }

                    // Start request #1 capturing pre-revocation good evidence (packets = 10) and STALL it!
                    coalescer.setSnapshot(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair, rxPackets: 10))
                    coalescer.holdNextCollections(1)
                    let startKind = rng.nextInt(upperBound: 2)
                    let deadFetchDone = DispatchSemaphore(value: 0)
                    let deadFetchGotNil = RTAtomicInt32(0)
                    if startKind == 0 {
                        rx.triggerPeriodicStatsPollForTesting()
                    } else {
                        Task {
                            let res = await rx.fetchStatistics()
                            if res == nil { deadFetchGotNil.store(1) }
                            deadFetchDone.signal()
                        }
                    }
                    XCTAssertTrue(coalescer.waitForCollectionStart(), "iter \(i): stalled native request #1 did not start")

                    // Revoke while #1 is stalled, advance monotonic clock > 60 ms, and set post-revocation state!
                    clockNs.withLock { $0 += 10_000_000 }
                    rx.recheckBoundary()
                    rx.flushWorkQueueSyncForTesting()

                    clockNs.withLock { $0 += cacheLifetimeNs + 20_000_000 }
                    let postIsForeign = rng.nextBool()
                    if postIsForeign {
                        coalescer.setSnapshot(makeSnapshot(timestampUs: wallTsUs + 90_000, pair: foreignPair, rxPackets: 99))
                    } else {
                        coalescer.setSnapshot(makeSnapshot(timestampUs: wallTsUs + 90_000, pair: goodRxPair, rxPackets: 42))
                    }

                    // Overlap polling + explicit fetchStatistics() while dead request #1 is STILL stalled!
                    rx.triggerPeriodicStatsPollForTesting()
                    let freshFetchDone = DispatchSemaphore(value: 0)
                    let freshFetchPkts = RTAtomicInt64(-1)
                    let fetchTaskSubmitted = DispatchSemaphore(value: 0)
                    Task {
                        fetchTaskSubmitted.signal()
                        let res = await rx.fetchStatistics()
                        freshFetchPkts.store(res.map { Int64($0.inboundAudioPacketsReceived) } ?? -2)
                        freshFetchDone.signal()
                    }
                    _ = fetchTaskSubmitted.wait(timeout: .now() + .seconds(2))
                    rx.flushWorkQueueSyncForTesting()

                    // Zero overlap while dead #1 is stalled!
                    XCTAssertEqual(coalescer.totalNativeRequests, 1, "iter \(i): issued 2nd native stats request while dead #1 still stalled!")
                    XCTAssertEqual(coalescer.coalescedOverlapCount, 0, "iter \(i): coalesced into stalled pre-revocation collection!")
                    XCTAssertFalse(rx.isBoundaryVerified)
                    memset(outBuf, 0x66, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufAllZero("iter \(i) while stalled stats collection draining")
                    totalClosedProbesChecked += 1

                    // Release stalled dead #1 -> drained & dropped -> fresh #2 runs after drain!
                    coalescer.releaseHeldCollection()
                    if startKind == 1 {
                        XCTAssertEqual(deadFetchDone.wait(timeout: .now() + .seconds(2)), .success)
                        XCTAssertEqual(deadFetchGotNil.load(), 1, "iter \(i): dead pre-revocation fetch did not return nil")
                    }
                    XCTAssertEqual(freshFetchDone.wait(timeout: .now() + .seconds(2)), .success)

                    XCTAssertEqual(coalescer.coalescedOverlapCount, 0, "iter \(i): WebRTC stats coalescing occurred!")
                    XCTAssertEqual(coalescer.maxConcurrentNative, 1, "iter \(i): concurrent native stats exceeded 1!")
                    XCTAssertEqual(rx.maxConcurrentNativeStatsRequestsForTesting, 1)
                    XCTAssertGreaterThanOrEqual(rx.discardedDeadStatsCountForTesting, 1)

                    if postIsForeign {
                        XCTAssertEqual(freshFetchPkts.load(), -2, "iter \(i): foreign post-drain fetch must return nil")
                        XCTAssertTrue(rx.isClosed, "iter \(i): foreign post-drain collection must close link")
                        XCTAssertEqual(rx.boundaryViolationCount, 1)
                        XCTAssertEqual(rx.receivedAudioPackets, 0, "iter \(i): dead(10) or foreign(99) leaked packet count")
                        memset(outBuf, 0x55, outSampleCount * MemoryLayout<Int16>.size)
                        rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                        assertOutBufAllZero("iter \(i) after foreign post-drain")
                        totalClosedProbesChecked += 1
                    } else {
                        XCTAssertEqual(freshFetchPkts.load(), 42, "iter \(i): fresh post-drain fetch must return 42")
                        XCTAssertTrue(rx.isBoundaryVerified)
                        XCTAssertTrue(rx.authorization.isOpen)
                        XCTAssertEqual(rx.receivedAudioPackets, 42)
                        memset(outBuf, 0, outSampleCount * MemoryLayout<Int16>.size)
                        rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                        assertOutBufNonZero("iter \(i) after valid post-drain")
                        totalPlayoutVerifiedPulls += 1
                    }
                    totalStalledCollectionsVerified += 1

                case 9:
                    // Template 9: `recheckBoundary()` against polling!
                    // Invalidation, quiescence, and reauthorization are ordered on workQueue: invalidation
                    // (`selected: nil`) is published strictly BEFORE later readiness (`selected: boundary`),
                    // and superseded invalidations are dropped.
                    let goodSnap = makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair)
                    let (tx, admTx) = try makeSenderLink(
                        fanOut: fanOut,
                        clockNs: clockNs,
                        quiesceTimeoutNs: 500_000_000,
                        statsProvider: { goodSnap }
                    )
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = tx.captureAdapter
                    defer { tx.close() }

                    let eventsLock = OSAllocatedUnfairLock<[LinkBoundary?]>(initialState: [])
                    let thirdEventSem = DispatchSemaphore(value: 0)
                    tx.onEvent = { ev in
                        if case .transport(_, _, let sel) = ev {
                            let count = eventsLock.withLock { list -> Int in
                                list.append(sel)
                                return list.count
                            }
                            if count == 3 {
                                thirdEventSem.signal()
                            }
                        }
                    }

                    // Initial verify -> event #1 is `selected: boundary`.
                    tx.evaluateBoundarySnapshotSyncForTesting(goodSnap)
                    XCTAssertTrue(tx.isAudioGateOpen)

                    let useDrainingCallback = rng.nextBool()
                    if useDrainingCallback {
                        let paused = DispatchSemaphore(value: 0)
                        let release = DispatchSemaphore(value: 0)
                        tx.captureAdapter!.setTestingHookAfterFinalAuthReadBeforeDeliver {
                            paused.signal()
                            _ = release.wait(timeout: .now() + .seconds(2))
                        }
                        let audioDone = DispatchSemaphore(value: 0)
                        workerA.async {
                            deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                            audioDone.signal()
                        }
                        XCTAssertEqual(paused.wait(timeout: .now() + .seconds(2)), .success)

                        clockNs.withLock { $0 += 10_000_000 }
                        tx.recheckBoundary()
                        // Advance clock > 60 ms and trigger polling while recheck quiescence is draining!
                        clockNs.withLock { $0 += cacheLifetimeNs + 15_000_000 }
                        tx.triggerPeriodicStatsPollForTesting()
                        XCTAssertFalse(tx.isBoundaryVerified, "iter \(i): polling reverified while draining!")

                        release.signal()
                        XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
                        tx.captureAdapter!.setTestingHookAfterFinalAuthReadBeforeDeliver(nil)
                    } else {
                        // Pause `recheckBoundary()` after synchronous revocation and BEFORE `workQueue.async`!
                        let pausedPreEnqueue = DispatchSemaphore(value: 0)
                        let releaseEnqueue = DispatchSemaphore(value: 0)
                        tx.testingHookBeforeEnqueueRecheckWork = {
                            pausedPreEnqueue.signal()
                            _ = releaseEnqueue.wait(timeout: .now() + .seconds(2))
                        }
                        let recheckDone = DispatchSemaphore(value: 0)
                        workerA.async {
                            clockNs.withLock { $0 += 10_000_000 }
                            tx.recheckBoundary()
                            recheckDone.signal()
                        }
                        XCTAssertEqual(pausedPreEnqueue.wait(timeout: .now() + .seconds(2)), .success)

                        // Advance clock > 60 ms and fire polling BEFORE `recheckBoundary()` reaches workQueue!
                        clockNs.withLock { $0 += cacheLifetimeNs + 15_000_000 }
                        tx.triggerPeriodicStatsPollForTesting()
                        tx.flushWorkQueueSyncForTesting()
                        XCTAssertFalse(tx.isBoundaryVerified, "iter \(i): polling reverified ahead of pending workQueue invalidation!")

                        releaseEnqueue.signal()
                        XCTAssertEqual(recheckDone.wait(timeout: .now() + .seconds(2)), .success)
                        tx.testingHookBeforeEnqueueRecheckWork = nil
                    }

                    XCTAssertEqual(thirdEventSem.wait(timeout: .now() + .seconds(2)), .success, "iter \(i): expected [boundary, nil, boundary] events")
                    tx.flushWorkQueueSyncForTesting()

                    // Also prove a superseded invalidation notice is dropped without publishing `selected: nil`!
                    tx.injectSupersededInvalidationNoticeForTesting(epoch: tx.authorization.currentEpoch)
                    XCTAssertGreaterThanOrEqual(tx.supersededInvalidationDropCountForTesting, 1)

                    let observedEvents = eventsLock.withLock { $0 }
                    XCTAssertEqual(
                        observedEvents,
                        [boundaryCopy, nil, boundaryCopy],
                        "iter \(i): invalidation (nil) must precede readiness (boundary), got \(observedEvents)"
                    )
                    XCTAssertTrue(tx.isBoundaryVerified)
                    XCTAssertTrue(tx.isAudioGateOpen)
                    let beforeCap = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: fmtIn48, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeCap + 1)
                    totalCaptureVerifiedDeliveries += 1
                    totalRecheckVsPollingVerified += 1

                case 10:
                    // Template 10:
                    // Steady-state consent-ping `in-progress` on same verified nominated pair while sender
                    // is actively delivering capture audio (admitted == 1, open), plus narrow rejection cases!
                    let inProgressTxPair = SelectedCandidatePairSnapshot(
                        localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                        localCandidateType: "host", localNetworkType: "vpn",
                        remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                        remoteCandidateType: "host", state: "in-progress", nominated: true, currentRoundTripTimeMs: 2.0
                    )
                    let snapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
                    let inDeliver = DispatchSemaphore(value: 0)
                    let releaseDeliver = DispatchSemaphore(value: 0)
                    let holdDeliver = RTAtomicInt32(0)
                    let (tx, admTx) = try makeSenderLink(
                        fanOut: fanOut,
                        clockNs: clockNs,
                        onRecordedDataEntered: {
                            if holdDeliver.compareExchange(expected: 1, desired: 2) {
                                inDeliver.signal()
                                _ = releaseDeliver.wait(timeout: .now() + .seconds(2))
                            }
                        },
                        statsProvider: { snapBox.withLock { $0 } }
                    )
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = tx.captureAdapter
                    defer { tx.close() }

                    // First auth MUST reject `in-progress`!
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: inProgressTxPair))
                    XCTAssertFalse(tx.isBoundaryVerified, "iter \(i): first auth accepted in-progress")
                    let beforePre = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: fmtIn48, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), beforePre)
                    totalClosedProbesChecked += 1

                    // Legitimate verification with `succeeded`.
                    clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)

                    // Hold an ordinary capture delivery admitted while OPEN and fetch same-epoch `in-progress` stats!
                    holdDeliver.store(1)
                    let audioDone = DispatchSemaphore(value: 0)
                    workerA.async {
                        deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                        audioDone.signal()
                    }
                    XCTAssertEqual(inDeliver.wait(timeout: .now() + .seconds(2)), .success)
                    XCTAssertEqual(tx.authorization.admittedDeliveriesCount, 1)

                    let inProgressSnap = makeSnapshot(timestampUs: wallTsUs + 5_000, pair: inProgressTxPair)
                    snapBox.withLock { $0 = inProgressSnap }
                    let fetchDone = DispatchSemaphore(value: 0)
                    let fetchOK = RTAtomicInt32(0)
                    Task {
                        let res = await tx.fetchStatistics()
                        if res != nil { fetchOK.store(1) }
                        fetchDone.signal()
                    }
                    XCTAssertEqual(fetchDone.wait(timeout: .now() + .seconds(2)), .success)
                    XCTAssertEqual(fetchOK.load(), 1, "iter \(i): same-epoch consent-ping stats rejected while open & delivering")
                    XCTAssertTrue(tx.isBoundaryVerified)
                    XCTAssertTrue(tx.isAudioGateOpen)
                    XCTAssertEqual(tx.staleEpochDiscardCountForTesting, 0)

                    releaseDeliver.signal()
                    XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
                    totalCaptureVerifiedDeliveries += 1

                    // Narrow rejection check (random: nominated=false OR post-revocation in-progress OR consent expiry).
                    let sub = rng.nextInt(upperBound: 3)
                    if sub == 0 {
                        let unnominated = SelectedCandidatePairSnapshot(
                            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                            localCandidateType: "host", localNetworkType: "vpn",
                            remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                            remoteCandidateType: "host", state: "in-progress", nominated: false, currentRoundTripTimeMs: 2.0
                        )
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 10_000, pair: unnominated))
                        XCTAssertFalse(tx.isBoundaryVerified, "iter \(i): unnominated in-progress must drop verification")
                    } else if sub == 1 {
                        clockNs.withLock { $0 += 10_000_000 }
                        tx.recheckBoundary()
                        tx.flushWorkQueueSyncForTesting()
                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 10_000, pair: inProgressTxPair))
                        XCTAssertFalse(tx.isBoundaryVerified, "iter \(i): post-revocation in-progress must not verify")
                    } else {
                        tx.injectIceConnectionStateForTesting(.disconnected)
                        tx.flushWorkQueueSyncForTesting()
                        XCTAssertFalse(tx.isBoundaryVerified)
                        tx.injectIceConnectionStateForTesting(.failed)
                        tx.flushWorkQueueSyncForTesting()
                        XCTAssertTrue(tx.isClosed, "iter \(i): consent expiry while in-progress must close link")
                    }
                    totalConsentPingAndOpenStatsVerified += 1

                case 11:
                    // Template 11: `recordBoundaryViolationAndClose()` with stalled capture callback
                    // enters common bounded close path and preserves `.boundaryViolation`!
                    let runFullTimeout = (rng.nextInt(upperBound: 5) == 0)
                    let (tx, _) = try makeSenderLink(
                        fanOut: fanOut,
                        clockNs: clockNs,
                        quiesceTimeoutNs: runFullTimeout ? 2_000_000 : 200_000_000
                    )
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = tx.captureAdapter
                    defer { tx.close() }
                    let cap = tx.captureAdapter!

                    let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
                    tx.onEvent = { ev in
                        if case .closed(let reason) = ev {
                            closedReasons.withLock { $0.append(reason) }
                        }
                    }
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)

                    let stalled = DispatchSemaphore(value: 0)
                    let release = DispatchSemaphore(value: 0)
                    cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                        stalled.signal()
                        _ = release.wait(timeout: .now() + .seconds(2))
                    }
                    let audioDone = DispatchSemaphore(value: 0)
                    workerA.async {
                        deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                        audioDone.signal()
                    }
                    XCTAssertEqual(stalled.wait(timeout: .now() + .seconds(2)), .success)

                    if !runFullTimeout {
                        // Release shortly so non-timeout path also exercises normal violation close.
                        workerB.async {
                            usleep(200)
                            release.signal()
                        }
                    }

                    let trigKind = rng.nextInt(upperBound: 3)
                    let violSnap = (trigKind == 0)
                        ? makeSnapshot(timestampUs: wallTsUs + 5_000, pair: foreignPair)
                        : makeSnapshot(timestampUs: wallTsUs + 5_000, pair: goodTxPair, remoteFP: wrongFP)
                    let trigDone = DispatchSemaphore(value: 0)
                    workerB.async {
                        if trigKind == 0 || trigKind == 1 {
                            tx.evaluateBoundarySnapshotSyncForTesting(violSnap)
                        } else {
                            tx.invalidateBoundary()
                        }
                        trigDone.signal()
                    }
                    XCTAssertEqual(trigDone.wait(timeout: .now() + .seconds(2)), .success, "iter \(i): violation close hung on stalled callback")
                    XCTAssertEqual(tx.closeState, .closed)
                    XCTAssertEqual(tx.boundaryViolationCount, 1)
                    XCTAssertEqual(closedReasons.withLock { $0 }, [.boundaryViolation], "iter \(i): lost .boundaryViolation reason")
                    XCTAssertEqual(fanOut.attachedConsumerCount, 0)

                    if runFullTimeout {
                        release.signal()
                        totalBoundaryViolationStalledVerified += 1
                    }
                    XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
                    let reclaimDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                    while DispatchTime.now().uptimeNanoseconds < reclaimDeadline && fanOut.abandonedSlotCountForTesting > 0 {
                        sched_yield()
                    }
                    XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 0)

                case 12:
                    // Template 12: `.willStop` + `.willStart`
                    // concurrent with stalled capture revocation & active background reclamation must
                    // never block stream events and must always reclaim cleanly once callback exits.
                    let runFullAbandon = (rng.nextInt(upperBound: 5) == 0)
                    let (tx, _) = try makeSenderLink(
                        fanOut: fanOut,
                        clockNs: clockNs,
                        quiesceTimeoutNs: runFullAbandon ? 2_000_000 : 200_000_000
                    )
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = tx.captureAdapter
                    defer { tx.close() }
                    let cap = tx.captureAdapter!

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)

                    let stalled = DispatchSemaphore(value: 0)
                    let release = DispatchSemaphore(value: 0)
                    cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                        stalled.signal()
                        _ = release.wait(timeout: .now() + .seconds(2))
                    }
                    let audioDone = DispatchSemaphore(value: 0)
                    workerA.async {
                        deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                        audioDone.signal()
                    }
                    XCTAssertEqual(stalled.wait(timeout: .now() + .seconds(2)), .success)

                    let willStopDone = DispatchSemaphore(value: 0)
                    workerB.async {
                        fanOut.handleStreamEvent(.willStop)
                        if runFullAbandon {
                            fanOut.handleStreamEvent(.willStart(StreamTiming(fmtIn48Local, buffer: 0.01, latency: 0), onDevice: true))
                        }
                        willStopDone.signal()
                    }

                    if runFullAbandon {
                        clockNs.withLock { $0 += 10_000_000 }
                        tx.recheckBoundary()
                        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                        while DispatchTime.now().uptimeNanoseconds < deadline && !tx.isClosed {
                            usleep(200)
                        }
                        XCTAssertTrue(tx.isClosed, "iter \(i): teardown blocked behind stalled callback")
                        XCTAssertEqual(willStopDone.wait(timeout: .now() + .seconds(2)), .success)
                        XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 1)
                        release.signal()
                        totalWillStopAbandonmentVerified += 1
                    } else {
                        XCTAssertEqual(willStopDone.wait(timeout: .now() + .seconds(2)), .success)
                        release.signal()
                    }
                    XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
                    let reclaimDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                    while DispatchTime.now().uptimeNanoseconds < reclaimDeadline && fanOut.abandonedSlotCountForTesting > 0 {
                        sched_yield()
                    }
                    XCTAssertEqual(fanOut.abandonedSlotCountForTesting, 0)

                case 13:
                    // Template 13: Missing native stats completion triggers per-request
                    // monotonic watchdog -> closes peer with `.unavailable`, resumes all waiters with `nil`,
                    // and never issues a second native request!
                    let dropCompletion = (rng.nextInt(upperBound: 5) == 0)
                    let nativeCount = RTAtomicInt32(0)
                    let reqStarted = DispatchSemaphore(value: 0)
                    let goodRxSnap = makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair, rxPackets: 19)
                    let (rx, _) = try makeReceiverLink(
                        router: router,
                        clockNs: clockNs,
                        statsRequestTimeoutNs: dropCompletion ? 2_000_000 : 500_000_000,
                        nativeStatsRequester: { _, completion in
                            _ = nativeCount.addAndFetch(1)
                            reqStarted.signal()
                            if !dropCompletion {
                                DispatchQueue.global(qos: .default).async {
                                    completion(goodRxSnap)
                                }
                            }
                        }
                    )
                    weakReceiver = rx; weakAuthRx = rx.authorization; weakPlay = rx.playoutAdapter
                    defer { rx.close() }

                    let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
                    rx.onEvent = { ev in
                        if case .closed(let reason) = ev {
                            closedReasons.withLock { $0.append(reason) }
                        }
                    }

                    let fetchDone1 = DispatchSemaphore(value: 0)
                    let gotSnap1 = RTAtomicInt32(0)
                    Task {
                        let r = await rx.fetchStatistics()
                        if r != nil { gotSnap1.store(1) }
                        fetchDone1.signal()
                    }
                    XCTAssertEqual(reqStarted.wait(timeout: .now() + .seconds(2)), .success)

                    if dropCompletion {
                        if rng.nextBool() {
                            clockNs.withLock { $0 += 10_000_000 }
                            rx.recheckBoundary()
                        }
                        let fetchDone2 = DispatchSemaphore(value: 0)
                        let gotSnap2 = RTAtomicInt32(0)
                        Task {
                            let r = await rx.fetchStatistics()
                            if r != nil { gotSnap2.store(1) }
                            fetchDone2.signal()
                        }
                        XCTAssertEqual(fetchDone1.wait(timeout: .now() + .seconds(2)), .success)
                        XCTAssertEqual(fetchDone2.wait(timeout: .now() + .seconds(2)), .success)
                        XCTAssertEqual(gotSnap1.load(), 0)
                        XCTAssertEqual(gotSnap2.load(), 0)
                        XCTAssertTrue(rx.isClosed, "iter \(i): missing stats watchdog did not close peer")
                        XCTAssertEqual(closedReasons.withLock { $0 }, [.unavailable])
                        XCTAssertEqual(nativeCount.load(), 1, "iter \(i): started second native stats request on wedged peer")
                        totalStatsWatchdogExpiryVerified += 1
                    } else {
                        XCTAssertEqual(fetchDone1.wait(timeout: .now() + .seconds(2)), .success)
                        XCTAssertEqual(gotSnap1.load(), 1)
                        XCTAssertFalse(rx.isClosed)
                        XCTAssertEqual(rx.statsWatchdogTimeoutCountForTesting, 0)
                    }

                case 14:
                    // Template 14: Revocation waiter descheduled past deadline while
                    // admitted callback finishes normally -> reloads counter after deadline and succeeds!
                    let simulateOverrun = (rng.nextInt(upperBound: 5) == 0)
                    let (tx, admTx) = try makeSenderLink(
                        fanOut: fanOut,
                        clockNs: clockNs,
                        quiesceTimeoutNs: simulateOverrun ? 2_000_000 : 200_000_000
                    )
                    weakSender = tx; weakAuthTx = tx.authorization; weakCap = tx.captureAdapter
                    defer { tx.close() }
                    let cap = tx.captureAdapter!

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)

                    let cbEntered = DispatchSemaphore(value: 0)
                    let cbRelease = DispatchSemaphore(value: 0)
                    cap.setTestingHookAfterFinalAuthReadBeforeDeliver {
                        cbEntered.signal()
                        _ = cbRelease.wait(timeout: .now() + .seconds(2))
                    }
                    let audioDone = DispatchSemaphore(value: 0)
                    workerA.async {
                        deliverCapture(fanOut, format: fmtIn48Local, frames: frames)
                        audioDone.signal()
                    }
                    XCTAssertEqual(cbEntered.wait(timeout: .now() + .seconds(2)), .success)

                    let waiterPaused = DispatchSemaphore(value: 0)
                    let waiterRelease = DispatchSemaphore(value: 0)
                    let firedOnce = RTAtomicInt32(0)
                    tx.authorization.testingHookBetweenCountAndDeadline = {
                        if firedOnce.compareExchange(expected: 0, desired: 1) {
                            waiterPaused.signal()
                            _ = waiterRelease.wait(timeout: .now() + .seconds(2))
                        }
                    }

                    clockNs.withLock { $0 += 10_000_000 }
                    tx.recheckBoundary()
                    XCTAssertEqual(waiterPaused.wait(timeout: .now() + .seconds(2)), .success)

                    // Release audio callback while waiter is descheduled, then sleep past 2 ms bound!
                    cbRelease.signal()
                    XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
                    if simulateOverrun {
                        usleep(3_500) // 3.5 ms > 2 ms bound!
                        totalDeadlineReloadSavedVerified += 1
                    }
                    waiterRelease.signal()
                    tx.flushWorkQueueSyncForTesting()
                    tx.authorization.testingHookBetweenCountAndDeadline = nil
                    cap.setTestingHookAfterFinalAuthReadBeforeDeliver(nil)

                    XCTAssertFalse(tx.isClosed, "iter \(i): healthy link falsely destroyed by waiter scheduling pause")
                    XCTAssertEqual(tx.authorization.revocationState, .closed)
                    XCTAssertEqual(tx.revocationQuiesceTimeoutCount, 0)

                    clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)
                    let beforeRec = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: fmtIn48, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeRec + 1)
                    totalCaptureVerifiedDeliveries += 1

                default:
                    // Template 7: Mixed multi-thread interleaving of verify, path change, cached/late reports,
                    // external gate, stream restart, second consumer attach/detach, and concurrent close!
                    let (tx, admTx) = try makeSenderLink(fanOut: fanOut, clockNs: clockNs, requireExplicitGate: true)
                    let (rx, _) = try makeReceiverLink(router: router, clockNs: clockNs)
                    weakSender = tx; weakReceiver = rx
                    weakAuthTx = tx.authorization; weakAuthRx = rx.authorization
                    weakCap = tx.captureAdapter; weakPlay = rx.playoutAdapter

                    var activeFmt = fmtIn48
                    let ops = 4 + rng.nextInt(upperBound: 5)
                    for _ in 0..<ops {
                        let op = rng.nextInt(upperBound: 7)
                        switch op {
                        case 0: // verify after cache lifetime
                            clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                        case 1: // path change
                            clockNs.withLock { $0 += 10_000_000 }
                            tx.recheckBoundary()
                            rx.recheckBoundary()
                            XCTAssertFalse(tx.authorization.isOpen)
                            XCTAssertFalse(rx.authorization.isOpen)
                        case 2: // pre-cache-expiry collection (rejected even if wall clock jumped forward!)
                            let staleTokenTx = StatisticsCollectionToken(
                                epoch: tx.authorization.currentEpoch,
                                requestedAtMonotonicNs: tx.authorization.freshnessDeadlineNs,
                                freshnessDeadlineNs: tx.authorization.freshnessDeadlineNs
                            )
                            let staleTokenRx = StatisticsCollectionToken(
                                epoch: rx.authorization.currentEpoch,
                                requestedAtMonotonicNs: rx.authorization.freshnessDeadlineNs,
                                freshnessDeadlineNs: rx.authorization.freshnessDeadlineNs
                            )
                            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 9_999_999, pair: goodTxPair), collection: staleTokenTx)
                            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 9_999_999, pair: goodRxPair), collection: staleTokenRx)
                        case 3: // external gate toggle
                            let nextOpen = rng.nextBool()
                            clockNs.withLock { $0 += 5_000_000 }
                            tx.setGate(nextOpen)
                        case 4: // stream restart (switching 44.1 <-> 48 kHz)
                            activeFmt = (activeFmt.sampleRate == 48_000) ? fmtIn44 : fmtIn48
                            fanOut.handleStreamEvent(.willStop)
                            fanOut.handleStreamEvent(.willStart(StreamTiming(activeFmt, buffer: 0.01, latency: 0), onDevice: true))
                        case 5: // attach & detach a second overlapping consumer
                            if let b = fanOut.makeAdapter() {
                                let delB = FakeADMDelegate(); delB.device = b
                                _ = b.initialize(with: delB)
                                _ = b.initializeRecording()
                                _ = b.startRecording()
                                b.detach()
                            }
                        default: // probe audio strictly respecting authorization state!
                            if !tx.authorization.isOpen {
                                let before = admTx.deliveredCallbacks.load()
                                deliverCapture(fanOut, format: activeFmt, frames: frames)
                                XCTAssertEqual(admTx.deliveredCallbacks.load(), before, "iter \(i): mixed chaos capture leaked while closed")
                                totalClosedProbesChecked += 1
                            }
                            if !rx.authorization.isOpen {
                                memset(outBuf, 0x11, outSampleCount * MemoryLayout<Int16>.size)
                                rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                                assertOutBufAllZero("iter \(i) mixed chaos rx closed")
                                totalClosedProbesChecked += 1
                            }
                        }
                    }

                    // Legitimate verification after chaos MUST bring BOTH capture and playout back!
                    tx.setGate(true)
                    clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    XCTAssertTrue(tx.isAudioGateOpen, "iter \(i): mixed chaos tx did not recover")
                    XCTAssertTrue(rx.authorization.isOpen, "iter \(i): mixed chaos rx did not recover")

                    let beforeFinal = admTx.deliveredCallbacks.load()
                    deliverCapture(fanOut, format: activeFmt, frames: frames)
                    XCTAssertEqual(admTx.deliveredCallbacks.load(), beforeFinal + 1, "iter \(i): mixed chaos capture silent after verify")
                    memset(outBuf, 0, outSampleCount * MemoryLayout<Int16>.size)
                    rx.playoutAdapter!.playoutPull(outBuf, 480, fmtOut48)
                    assertOutBufNonZero("iter \(i) mixed chaos rx recovery")
                    totalCaptureVerifiedDeliveries += 1
                    totalPlayoutVerifiedPulls += 1

                    // Close from multiple threads concurrently!
                    let cg = DispatchGroup()
                    for _ in 0..<2 {
                        cg.enter()
                        workerA.async { tx.close(); cg.leave() }
                        cg.enter()
                        workerB.async { rx.close(); cg.leave() }
                    }
                    XCTAssertEqual(cg.wait(timeout: .now() + .seconds(10)), .success)
                }
            }

            // Assert EVERYTHING is released at the end of EVERY iteration!
            XCTAssertEqual(fanOut.attachedConsumerCount, 0, "iter \(i): CaptureFanOut consumer leaked")
            XCTAssertNil(router.routedAdapter, "iter \(i): PlayoutRouter routed adapter leaked")

            // Give any async reclaimer or queue-release tail time to finish before asserting zero leaks.
            // Fast spin for the common sub-millisecond case, then wait for reclaimers and bounded 10 s poll under heavy host load.
            var spin = 0
            while (weakSender != nil || weakReceiver != nil || weakAuthTx != nil || weakAuthRx != nil || weakCap != nil || weakPlay != nil) && spin < 200 {
                sched_yield()
                spin += 1
            }
            if weakSender != nil || weakReceiver != nil || weakAuthTx != nil || weakAuthRx != nil || weakCap != nil || weakPlay != nil {
                fanOut.waitForReclaimForTesting()
                router.waitForReclaimForTesting()
                let releaseDeadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
                while (weakSender != nil || weakReceiver != nil || weakAuthTx != nil || weakAuthRx != nil || weakCap != nil || weakPlay != nil)
                    && DispatchTime.now().uptimeNanoseconds < releaseDeadline
                {
                    usleep(1_000)
                }
            }
            XCTAssertNil(weakSender, "iter \(i): sender RTCLink leaked")
            XCTAssertNil(weakReceiver, "iter \(i): receiver RTCLink leaked")
            XCTAssertNil(weakAuthTx, "iter \(i): sender LinkAudioAuthorization leaked")
            XCTAssertNil(weakAuthRx, "iter \(i): receiver LinkAudioAuthorization leaked")
            XCTAssertNil(weakCap, "iter \(i): CaptureDeviceAdapter leaked")
            XCTAssertNil(weakPlay, "iter \(i): PlayoutDeviceAdapter leaked")
            totalWeakRefsVerifiedNil += 1
        }

        let elapsedS = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0
        XCTAssertEqual(countsByTemplate.reduce(0, +), totalIterations)
        XCTAssertEqual(totalWeakRefsVerifiedNil, totalIterations)
        XCTAssertGreaterThan(totalCaptureQuiesceTimeoutsVerified, 0, "Expected bounded quiesce timeout fail-closed to be exercised")
        XCTAssertGreaterThan(totalStalledCollectionsVerified, 0, "Expected stalled statistics collections to be exercised")
        XCTAssertGreaterThan(totalRecheckVsPollingVerified, 0, "Expected recheckBoundary vs polling ordering to be exercised")
        XCTAssertGreaterThan(totalConsentPingAndOpenStatsVerified, 0, "Expected consent-ping & open-sender stats to be exercised")
        XCTAssertGreaterThan(totalBoundaryViolationStalledVerified, 0, "Expected stalled boundary-violation teardown to be exercised")
        XCTAssertGreaterThan(totalWillStopAbandonmentVerified, 0, "Expected .willStop vs abandonment race to be exercised")
        XCTAssertGreaterThan(totalStatsWatchdogExpiryVerified, 0, "Expected missing-completion stats watchdog expiry to be exercised")
        XCTAssertGreaterThan(totalDeadlineReloadSavedVerified, 0, "Expected post-deadline counter reload to be exercised")
        print(String(
            format: "STRESS_20000_PROOF iterations=%d templates=%@ closedProbes=%lld verifiedCapture=%lld verifiedPlayout=%lld stalledCollections=%lld quiesceTimeouts=%lld recheckVsPoll=%lld consentOpenStats=%lld violStalled=%lld willStopAbandon=%lld statsWatchdog=%lld deadlineReload=%lld released=%d elapsed=%.2fs",
            totalIterations,
            String(describing: countsByTemplate),
            totalClosedProbesChecked,
            totalCaptureVerifiedDeliveries,
            totalPlayoutVerifiedPulls,
            totalStalledCollectionsVerified,
            totalCaptureQuiesceTimeoutsVerified,
            totalRecheckVsPollingVerified,
            totalConsentPingAndOpenStatsVerified,
            totalBoundaryViolationStalledVerified,
            totalWillStopAbandonmentVerified,
            totalStatsWatchdogExpiryVerified,
            totalDeadlineReloadSavedVerified,
            totalWeakRefsVerifiedNil,
            elapsedS
        ))
    }
}
