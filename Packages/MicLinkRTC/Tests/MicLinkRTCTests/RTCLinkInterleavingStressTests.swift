// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicLinkRT
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

// MARK: - Deterministic PRNG & Test Doubles

private struct SeededRNG {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(upperBound: Int) -> Int { Int(nextUInt64() % UInt64(upperBound)) }
    mutating func nextBool() -> Bool { (nextUInt64() & 1) != 0 }
}

private struct StressBoundaryChecker: BoundaryInterfaceChecking {
    let valid: Bool
    func verify(localAddress: String, interfaceIndex: UInt32) -> Bool { valid }
}

/// Physical capture double with atomic mute zeroing samples before the installed `CaptureSink`.
private final class DirectPhysicalCapture: AudioCaptureStream, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<CaptureSink?>(initialState: nil)
    private let mutedAtomic = RTAtomicInt32(0)
    private let onStreamEventLock = OSAllocatedUnfairLock<(@Sendable (StreamEvent) -> Void)?>(initialState: nil)

    var format: PCMFormat { PCMFormat(sampleRate: 48_000, channels: 1) }
    var timing: StreamTiming { StreamTiming(format, buffer: 0.01, latency: 0) }
    var state: CaptureState { .running }
    var onState: (@MainActor (CaptureState) -> Void)?
    var onFormatChange: (@Sendable (PCMFormat) -> Void)?
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { onStreamEventLock.withLock { $0 } }
        set { onStreamEventLock.withLock { $0 = newValue } }
    }
    var sink: CaptureSink? {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
    var muted: Bool {
        get { mutedAtomic.load() != 0 }
        set { mutedAtomic.store(newValue ? 1 : 0) }
    }
    var levelDBFS: Float { muted ? -120 : -20 }
    var categoryGuardCount: Int { 0 }
    func replaceSink(_ s: CaptureSink?) { lock.withLock { $0 = s } }
    func start(_ settings: CaptureSettings) throws {}
    func apply(_ settings: CaptureSettings) {}
    func retryNow() {}
    func stop() {}

    /// Delivers samples through the installed physical `CaptureSink`, zeroing when `muted == true`
    /// (matching iPad capture real-time mute semantics).
    func push(sampleValue: Int16, frames: Int, format: PCMFormat, hostTime: UInt64 = mach_absolute_time()) {
        guard let s = lock.withLock({ $0 }), frames > 0, format.channels > 0 else { return }
        let value: Int16 = (mutedAtomic.load() != 0) ? 0 : sampleValue
        let count = frames * format.channels
        var buf = [Int16](repeating: value, count: count)
        buf.withUnsafeBufferPointer { ptr in
            s(ptr.baseAddress!, frames, format, hostTime)
        }
    }
}

private final class DirectPhysicalOutput: LoopbackOutput, @unchecked Sendable {
    private let pullLock = OSAllocatedUnfairLock<PlayoutPull?>(initialState: nil)
    private let onStreamEventLock = OSAllocatedUnfairLock<(@Sendable (StreamEvent) -> Void)?>(initialState: nil)
    private let onStateLock = OSAllocatedUnfairLock<(@Sendable (UInt64, OutputState) -> Void)?>(initialState: nil)

    var levelDBFS: Float { -120 }
    var onState: (@Sendable (UInt64, OutputState) -> Void)? {
        get { onStateLock.withLock { $0 } }
        set { onStateLock.withLock { $0 = newValue } }
    }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { onStreamEventLock.withLock { $0 } }
        set { onStreamEventLock.withLock { $0 = newValue } }
    }
    func replacePull(_ p: PlayoutPull?) { pullLock.withLock { $0 = p } }
    func setRunning(_ running: Bool, token: UInt64) {}
    func pull(_ buf: UnsafeMutablePointer<Int16>, frames: Int, format: PCMFormat) {
        if let p = pullLock.withLock({ $0 }) {
            p(buf, frames, format)
        } else {
            memset(buf, 0, frames * format.channels * MemoryLayout<Int16>.size)
        }
    }
}

/// Lightweight coalescing native stats double modeling WebRTC's `RTCStatsCollector::GetStatsReport`.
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
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let startedSemaphore = DispatchSemaphore(value: 0)

    func setSnapshot(_ snap: RTCStatisticsSnapshot?) { lock.withLock { $0.currentSnapshot = snap } }
    func holdNextCollections(_ count: Int) { lock.withLock { $0.holdRemaining = count } }
    var totalNativeRequests: Int { lock.withLock { $0.totalNativeRequests } }
    var coalescedOverlapCount: Int { lock.withLock { $0.coalescedOverlapCount } }
    var maxConcurrentNative: Int { lock.withLock { $0.maxConcurrentNative } }

    func waitForCollectionStart(timeoutSeconds: Double = 5.0) -> Bool {
        startedSemaphore.wait(timeout: .now() + timeoutSeconds) == .success
    }

    func request(_ requestID: UInt64, completion: @escaping @Sendable (RTCStatisticsSnapshot?) -> Void) {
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
                for cb in immediate.1 { cb(immediate.0) }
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
            for cb in batch.1 { cb(batch.0) }
        }
    }
}

// MARK: - Process Resource & Release-Latency Accounting (macOS & iOS Simulator, TSan-Safe)

private struct ProcessResourceSnapshot: Sendable {
    let totalThreads: Int
    let captureWorkerThreads: Int
    let playoutWorkerThreads: Int
    let threadIDs: Set<UInt64>
    let machPortCount: Int
    let openFDCount: Int
    let vmRegionCount: Int

    var summary: String {
        "threads=\(totalThreads)(capW=\(captureWorkerThreads),playW=\(playoutWorkerThreads)) ports=\(machPortCount) fds=\(openFDCount) vmRegions=\(vmRegionCount)"
    }

    static func capture() -> ProcessResourceSnapshot {
        var totalThreads = 0
        var captureWorkers = 0
        var playoutWorkers = 0
        var tids = Set<UInt64>()

        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS, let list = threadList {
            totalThreads = Int(threadCount)
            for idx in 0..<Int(threadCount) {
                let th = list[idx]

                var idInfo = thread_identifier_info_data_t()
                var idCount = mach_msg_type_number_t(
                    MemoryLayout<thread_identifier_info_data_t>.stride / MemoryLayout<integer_t>.stride
                )
                let idKr = withUnsafeMutablePointer(to: &idInfo) { ptr in
                    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(idCount)) {
                        thread_info(th, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &idCount)
                    }
                }
                if idKr == KERN_SUCCESS && idInfo.thread_id != 0 {
                    tids.insert(idInfo.thread_id)
                }

                var extInfo = thread_extended_info_data_t()
                var extCount = mach_msg_type_number_t(
                    MemoryLayout<thread_extended_info_data_t>.stride / MemoryLayout<integer_t>.stride
                )
                let extKr = withUnsafeMutablePointer(to: &extInfo) { ptr in
                    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(extCount)) {
                        thread_info(th, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &extCount)
                    }
                }
                if extKr == KERN_SUCCESS {
                    let name = withUnsafeBytes(of: &extInfo.pth_name) { raw -> String in
                        var bytes: [UInt8] = []
                        bytes.reserveCapacity(64)
                        for b in raw {
                            if b == 0 { break }
                            bytes.append(b)
                        }
                        return String(decoding: bytes, as: UTF8.self)
                    }
                    if name == "MicLinkRTC.CaptureWorker" {
                        captureWorkers += 1
                    } else if name == "MicLinkRTC.PlayoutWorker" {
                        playoutWorkers += 1
                    }
                }

                mach_port_deallocate(mach_task_self_, th)
            }
            vm_deallocate(
                mach_task_self_,
                vm_address_t(bitPattern: list),
                vm_size_t(threadCount) * vm_size_t(MemoryLayout<thread_act_t>.stride)
            )
        }

        var names: mach_port_name_array_t?
        var namesCount: mach_msg_type_number_t = 0
        var types: mach_port_type_array_t?
        var typesCount: mach_msg_type_number_t = 0
        var portCount = 0
        if mach_port_names(mach_task_self_, &names, &namesCount, &types, &typesCount) == KERN_SUCCESS {
            portCount = Int(namesCount)
            if let names {
                vm_deallocate(
                    mach_task_self_,
                    vm_address_t(bitPattern: names),
                    vm_size_t(namesCount) * vm_size_t(MemoryLayout<mach_port_name_t>.stride)
                )
            }
            if let types {
                vm_deallocate(
                    mach_task_self_,
                    vm_address_t(bitPattern: types),
                    vm_size_t(typesCount) * vm_size_t(MemoryLayout<mach_port_type_t>.stride)
                )
            }
        }

        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        var vmRegions = 0
        let vmKr = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if vmKr == KERN_SUCCESS {
            vmRegions = Int(vmInfo.region_count)
        }

        let fdCount = countOpenFileDescriptors()
        return ProcessResourceSnapshot(
            totalThreads: totalThreads,
            captureWorkerThreads: captureWorkers,
            playoutWorkerThreads: playoutWorkers,
            threadIDs: tids,
            machPortCount: portCount,
            openFDCount: fdCount,
            vmRegionCount: vmRegions
        )
    }

    private static func countOpenFileDescriptors() -> Int {
        if let dir = opendir("/dev/fd") {
            defer { closedir(dir) }
            let dirFD = dirfd(dir)
            var count = 0
            while let ent = readdir(dir) {
                let name = withUnsafeBytes(of: &ent.pointee.d_name) { raw -> String in
                    var bytes: [UInt8] = []
                    bytes.reserveCapacity(16)
                    for b in raw {
                        if b == 0 { break }
                        bytes.append(b)
                    }
                    return String(decoding: bytes, as: UTF8.self)
                }
                if let fd = Int32(name), fd != dirFD {
                    count += 1
                }
            }
            return count
        }
        var rl = rlimit()
        let limit = (getrlimit(RLIMIT_NOFILE, &rl) == 0) ? min(Int(rl.rlim_cur), 16_384) : 4096
        var count = 0
        for fd in 0..<limit {
            if fcntl(Int32(fd), F_GETFD) != -1 { count += 1 }
        }
        return count
    }
}

/// Condition-based wait tracker (zero fixed sleeps) distinguishing "released late" from "never released".
private struct ReleaseWaitTracker {
    var totalChecks: Int = 0
    var immediateCount: Int = 0
    var lateCount: Int = 0
    var longestLateMs: Double = 0
    var longestLateDetail: String = "none"

    mutating func waitUntilReleased(
        iteration: Int,
        label: String,
        limitSeconds: Double = 15.0,
        pendingItems: () -> [String]
    ) -> (released: Bool, waitedMs: Double, remaining: [String]) {
        totalChecks += 1
        let initial = pendingItems()
        if initial.isEmpty {
            immediateCount += 1
            return (true, 0, [])
        }
        let startNs = cmic_monotonic_now_ns()
        let deadlineNs = startNs &+ UInt64(limitSeconds * 1_000_000_000.0)
        var spin = 0
        while true {
            let current = pendingItems()
            if current.isEmpty {
                let waitedMs = Double(cmic_monotonic_now_ns() &- startNs) / 1_000_000.0
                lateCount += 1
                if waitedMs > longestLateMs {
                    longestLateMs = waitedMs
                    longestLateDetail = "iter=\(iteration)(\(label),initial=\(initial.joined(separator: ",")))"
                }
                return (true, waitedMs, [])
            }
            let nowNs = cmic_monotonic_now_ns()
            if nowNs >= deadlineNs {
                let waitedMs = Double(nowNs &- startNs) / 1_000_000.0
                return (false, waitedMs, current)
            }
            if spin < 64 {
                sched_yield()
                spin += 1
            } else {
                usleep(500)
            }
        }
    }

    mutating func waitUntilReleasedAsync(
        iteration: Int,
        label: String,
        limitSeconds: Double = 30.0,
        pendingItems: () -> [String]
    ) async -> (released: Bool, waitedMs: Double, remaining: [String]) {
        totalChecks += 1
        let initial = pendingItems()
        if initial.isEmpty {
            immediateCount += 1
            return (true, 0, [])
        }
        let startNs = cmic_monotonic_now_ns()
        let deadlineNs = startNs &+ UInt64(limitSeconds * 1_000_000_000.0)
        var spin = 0
        while true {
            let current = pendingItems()
            if current.isEmpty {
                let waitedMs = Double(cmic_monotonic_now_ns() &- startNs) / 1_000_000.0
                lateCount += 1
                if waitedMs > longestLateMs {
                    longestLateMs = waitedMs
                    longestLateDetail = "iter=\(iteration)(\(label),initial=\(initial.joined(separator: ",")))"
                }
                return (true, waitedMs, [])
            }
            let nowNs = cmic_monotonic_now_ns()
            if nowNs >= deadlineNs {
                let waitedMs = Double(nowNs &- startNs) / 1_000_000.0
                return (false, waitedMs, current)
            }
            if spin < 32 {
                await Task.yield()
                spin += 1
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }
}

/// Deterministic + real multi-thread concurrent interleaving and resource-release stress tests
/// across `RTCLink`, `CaptureFanOut`, `CaptureDeviceAdapter`, `CaptureWorker`,
/// `PlayoutRouter`, `PlayoutDeviceAdapter`, and `PlayoutWorker`.
final class RTCLinkInterleavingStressTests: XCTestCase {
    private let sampleBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.20.1", index: 11)
    private let sampleFP = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"
    private let wrongFP  = "FF:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"
    private let fmtIn48 = PCMFormat(sampleRate: 48_000, channels: 1)
    private let fmtIn44 = PCMFormat(sampleRate: 44_100, channels: 1)
    private let fmtOut48 = PCMFormat(sampleRate: 48_000, channels: 2)

    private func makeGoodPair() -> SelectedCandidatePairSnapshot {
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

    private func makeCheapSender(
        fanOut: CaptureFanOut,
        clockNs: OSAllocatedUnfairLock<UInt64>,
        requireExplicitGate: Bool = false,
        statsRequestTimeoutNs: UInt64 = RTCLink.defaultStatsRequestTimeoutNs,
        statsProvider: (@Sendable () -> RTCStatisticsSnapshot?)? = nil,
        nativeStatsRequester: (@Sendable (UInt64, @escaping @Sendable (RTCStatisticsSnapshot?) -> Void) -> Void)? = nil
    ) throws -> (link: RTCLink, adm: FakeADMDelegate) {
        var cfg = RTCLinkConfiguration(
            requireExplicitGate: requireExplicitGate,
            statsPollIntervalMs: 0,
            interfaceChecker: StressBoundaryChecker(valid: true)
        )
        cfg.monotonicClockNs = { clockNs.withLock { $0 } }
        cfg.statsRequestTimeoutNs = statsRequestTimeoutNs
        cfg.testingFreshnessRetryDelayMs = 2
        cfg.testingStatsProvider = statsProvider
        cfg.testingNativeStatsRequester = nativeStatsRequester

        let link = try RTCLink.makeSenderWithoutPeerConnectionForTesting(
            boundary: sampleBoundary,
            fanOut: fanOut,
            configuration: cfg
        )
        guard let cap = link.captureAdapter else {
            link.close()
            throw SignalFailure.internalError
        }
        let adm = FakeADMDelegate()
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

    private func makeCheapReceiver(
        router: PlayoutRouter,
        clockNs: OSAllocatedUnfairLock<UInt64>,
        requireExplicitGate: Bool = false,
        fillValue: Int16 = 1234,
        statsRequestTimeoutNs: UInt64 = RTCLink.defaultStatsRequestTimeoutNs,
        statsProvider: (@Sendable () -> RTCStatisticsSnapshot?)? = nil,
        nativeStatsRequester: (@Sendable (UInt64, @escaping @Sendable (RTCStatisticsSnapshot?) -> Void) -> Void)? = nil
    ) throws -> (link: RTCLink, adm: FakeADMDelegate) {
        var cfg = RTCLinkConfiguration(
            requireExplicitGate: requireExplicitGate,
            statsPollIntervalMs: 0,
            interfaceChecker: StressBoundaryChecker(valid: true)
        )
        cfg.monotonicClockNs = { clockNs.withLock { $0 } }
        cfg.statsRequestTimeoutNs = statsRequestTimeoutNs
        cfg.testingFreshnessRetryDelayMs = 2
        cfg.testingStatsProvider = statsProvider
        cfg.testingNativeStatsRequester = nativeStatsRequester

        let link = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(
            boundary: sampleBoundary,
            playoutRouter: router,
            configuration: cfg
        )
        guard let play = link.playoutAdapter else {
            link.close()
            throw SignalFailure.internalError
        }
        let adm = FakeADMDelegate()
        adm.device = play
        adm.setPlayoutFillValue(fillValue)
        guard play.initialize(with: adm), play.initializePlayout(), play.startPlayout() else {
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

    /// Probes both consumer slots on `PlayoutRouter` without modifying product code:
    /// both `makeAdapter()` calls succeed iff 0 of 2 playout consumer slots are occupied.
    private func probeBothPlayoutSlotsFree(_ router: PlayoutRouter) -> Bool {
        let s0 = router.makeAdapter()
        let s1 = router.makeAdapter()
        let bothFree = (s0 != nil && s1 != nil)
        s0?.detach()
        s1?.detach()
        return bothFree
    }

    private func probeBothCaptureSlotsFree(_ fanOut: CaptureFanOut) -> Bool {
        guard fanOut.attachedConsumerCount == 0 else { return false }
        let s0 = fanOut.makeAdapter()
        let s1 = fanOut.makeAdapter()
        let bothFree = (s0 != nil && s1 != nil)
        s0?.detach()
        s1?.detach()
        return bothFree && fanOut.attachedConsumerCount == 0
    }

    private func waitForProcessResourcesToSettle(
        baseline: ProcessResourceSnapshot,
        baselineCounters: PlayoutResourceCounters,
        baselineRegistryEntries: Int?,
        shutDownWorkerTIDs: Set<UInt64>,
        threadTolerance: Int,
        portTolerance: Int,
        fdTolerance: Int,
        vmRegionTolerance: Int,
        limitSeconds: Double = 20.0
    ) -> (settled: Bool, waitedMs: Double, final: ProcessResourceSnapshot, issues: [String]) {
        let startNs = cmic_monotonic_now_ns()
        let deadlineNs = startNs &+ UInt64(limitSeconds * 1_000_000_000.0)
        var lastSnap = ProcessResourceSnapshot.capture()
        var lastIssues: [String] = []
        while true {
            lastSnap = ProcessResourceSnapshot.capture()
            let counters = PlayoutRouter.resourceCounters()
            var issues: [String] = []
            if lastSnap.captureWorkerThreads != baseline.captureWorkerThreads {
                issues.append("captureWorkerThreads=\(lastSnap.captureWorkerThreads)!=baseline(\(baseline.captureWorkerThreads))")
            }
            if lastSnap.playoutWorkerThreads != baseline.playoutWorkerThreads {
                issues.append("playoutWorkerThreads=\(lastSnap.playoutWorkerThreads)!=baseline(\(baseline.playoutWorkerThreads))")
            }
            let aliveWorkers = shutDownWorkerTIDs.intersection(lastSnap.threadIDs)
            if !aliveWorkers.isEmpty {
                issues.append("aliveShutDownWorkerTIDs=\(aliveWorkers.sorted())")
            }
            if lastSnap.totalThreads > baseline.totalThreads + threadTolerance {
                issues.append("totalThreads=\(lastSnap.totalThreads)>baseline(\(baseline.totalThreads))+\(threadTolerance)")
            }
            if lastSnap.machPortCount > baseline.machPortCount + portTolerance {
                issues.append("machPorts=\(lastSnap.machPortCount)>baseline(\(baseline.machPortCount))+\(portTolerance)")
            }
            if lastSnap.openFDCount > baseline.openFDCount + fdTolerance {
                issues.append("openFDs=\(lastSnap.openFDCount)>baseline(\(baseline.openFDCount))+\(fdTolerance)")
            }
            if lastSnap.vmRegionCount > baseline.vmRegionCount + vmRegionTolerance {
                issues.append("vmRegions=\(lastSnap.vmRegionCount)>baseline(\(baseline.vmRegionCount))+\(vmRegionTolerance)")
            }
            if counters.installedBindings != baselineCounters.installedBindings {
                issues.append("installedBindings=\(counters.installedBindings)!=baseline(\(baselineCounters.installedBindings))")
            }
            if counters.activeRoutes != 0 {
                issues.append("activeRoutes=\(counters.activeRoutes)")
            }
            if counters.concurrentDevicePulls != 0 {
                issues.append("concurrentDevicePulls=\(counters.concurrentDevicePulls)")
            }
            #if DEBUG
            if let baseReg = baselineRegistryEntries {
                let curReg = PhysicalBindingRegistry.shared.entryCountForTesting
                if curReg != baseReg {
                    issues.append("bindingRegistryEntries=\(curReg)!=baseline(\(baseReg))")
                }
            }
            #endif
            lastIssues = issues
            if issues.isEmpty {
                let waitedMs = Double(cmic_monotonic_now_ns() &- startNs) / 1_000_000.0
                return (true, waitedMs, lastSnap, [])
            }
            let nowNs = cmic_monotonic_now_ns()
            if nowNs >= deadlineNs {
                let waitedMs = Double(nowNs &- startNs) / 1_000_000.0
                return (false, waitedMs, lastSnap, lastIssues)
            }
            usleep(2_000)
        }
    }

    // MARK: - C5 Concurrent Multi-Thread Tagged-Sample Proof (with full release verification)

    /// C5: Concurrent gate, evidence, installed physical capture/playout callbacks, and consumer retirement
    /// on separate real threads with distinguishable closed-period poison vs open-period tagged samples,
    /// followed by full object/worker release verification.
    func testConcurrentGateEvidencePhysicalCallbacksAndRetirementWithTaggedSamples() throws {
        weak var weakTx: RTCLink?
        weak var weakRx: RTCLink?
        weak var weakCap: CaptureDeviceAdapter?
        weak var weakPlay: PlayoutDeviceAdapter?
        weak var weakFanOut: CaptureFanOut?
        weak var weakRouter: PlayoutRouter?
        weak var weakCapWorker: CaptureWorker?
        weak var weakPlayWorker: PlayoutWorker?
        var workerTIDs = Set<UInt64>()

        let physCap = DirectPhysicalCapture()
        let physOut = DirectPhysicalOutput()

        try autoreleasepool {
            let fanOut = CaptureFanOut(stream: physCap, assumeStreamInitiallyActive: true)
            let router = PlayoutRouter(output: physOut)
            cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
            weakFanOut = fanOut; weakRouter = router
            weakCapWorker = fanOut.worker; weakPlayWorker = router.worker
            #if DEBUG
            if fanOut.workerThreadIDForTesting != 0 { workerTIDs.insert(fanOut.workerThreadIDForTesting) }
            if router.workerThreadIDForTesting != 0 { workerTIDs.insert(router.workerThreadIDForTesting) }
            #endif
            physOut.onStreamEvent?(.willStart(StreamTiming(fmtOut48, buffer: 0.01, latency: 0), onDevice: true))
            guard let installedSink = physCap.sink else { return XCTFail("Missing installed sink") }

            let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000_000)
            var txCfg = RTCLinkConfiguration(requireExplicitGate: true, statsPollIntervalMs: 0, interfaceChecker: StressBoundaryChecker(valid: true))
            txCfg.monotonicClockNs = { clockNs.withLock { $0 } }
            txCfg.statsCacheLifetimeNs = 10_000_000
            var rxCfg = txCfg; rxCfg.requireExplicitGate = false

            let tx = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: sampleBoundary, fanOut: fanOut, configuration: txCfg)
            let rx = try RTCLink.makeReceiverWithoutPeerConnectionForTesting(boundary: sampleBoundary, playoutRouter: router, configuration: rxCfg)
            weakTx = tx; weakRx = rx; weakCap = tx.captureAdapter; weakPlay = rx.playoutAdapter
            defer { tx.close(); rx.close() }

            guard let cap = tx.captureAdapter, let play = rx.playoutAdapter else { return XCTFail() }
            let admTx = FakeADMDelegate(); admTx.device = cap; admTx.captureRecordedSamples = true
            let admRx = FakeADMDelegate(); admRx.device = play; admRx.setPlayoutFillValue(1234)
            XCTAssertTrue(cap.initialize(with: admTx)); XCTAssertTrue(cap.initializeRecording()); XCTAssertTrue(cap.startRecording())
            XCTAssertTrue(waitForCondition { cap.isADMReady })
            XCTAssertTrue(play.initialize(with: admRx)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())

            tx.seedTransportStateForTesting(hasAppliedAnswer: true, iceConnected: true, peerConnectionConnected: true, expectedRemoteFingerprint: sampleFP, delegatePair: nil)
            rx.seedTransportStateForTesting(hasAppliedAnswer: true, iceConnected: true, peerConnectionConnected: true, expectedRemoteFingerprint: sampleFP, delegatePair: nil)

            let poisonTag: Int16 = -9999, openTag: Int16 = 4321
            let activeTag = RTAtomicInt32(Int32(poisonTag))
            let openPushes = RTAtomicInt64(0)
            let stop = RTAtomicInt32(0)
            let playLeaks = RTAtomicInt64(0), playNonZero = RTAtomicInt64(0)
            let rxClosedGate = RTAtomicInt32(1)
            // Local copies: Swift 6.1 (Xcode 16) rejects a capture of the test case in these closures.
            let fmtIn = fmtIn48, fmtOut = fmtOut48
            let wg = DispatchGroup()

            wg.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                defer { wg.leave() }
                var buf = [Int16](repeating: 0, count: 480)
                while stop.load() == 0 {
                    // Capture hostTime BEFORE reading activeTag so a poisonTag chunk can never be
                    // stamped with a post-opening timestamp if this thread is preempted mid-loop.
                    let hostTime = mach_absolute_time()
                    let tag = Int16(truncatingIfNeeded: activeTag.load())
                    for i in 0..<480 { buf[i] = tag }
                    buf.withUnsafeBufferPointer { installedSink($0.baseAddress!, 480, fmtIn, hostTime) }
                    if tag == openTag { _ = openPushes.addAndFetch(1) }
                    usleep(1_000)
                }
            }

            wg.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                defer { wg.leave() }
                var out = [Int16](repeating: 0, count: 256 * 2)
                while stop.load() == 0 {
                    let closedBefore = rxClosedGate.load() == 1
                    out.withUnsafeMutableBufferPointer { physOut.pull($0.baseAddress!, frames: 256, format: fmtOut) }
                    let closedAfter = rxClosedGate.load() == 1
                    if out.contains(where: { $0 != 0 }) {
                        _ = playNonZero.addAndFetch(1)
                        if closedBefore && closedAfter { _ = playLeaks.addAndFetch(1) }
                    }
                    usleep(800)
                }
            }

            wg.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { wg.leave() }
                for _ in 0..<40 {
                    if stop.load() != 0 { break }
                    if let c2 = fanOut.makeAdapter() { c2.detach() }
                    if let p2 = router.makeAdapter() { p2.detach() }
                    usleep(3_000)
                }
            }

            for cycle in 0..<20 {
                tx.setGate(false); rx.recheckBoundary(); rx.flushWorkQueueSyncForTesting()
                rxClosedGate.store(1)
                activeTag.store(Int32(poisonTag))
                usleep(6_000)

                let openBefore = openPushes.load()
                activeTag.store(Int32(openTag))
                // Wait until the capture thread has completed at least one openTag push so no
                // in-flight poisonTag push can carry a post-opening timestamp.
                XCTAssertTrue(waitForCondition { openPushes.load() > openBefore })
                clockNs.withLock { $0 += 30_000_000 }
                tx.setGate(true)
                tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: Double(cycle + 1), pair: makeGoodPair()))
                rxClosedGate.store(0)
                rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: Double(cycle + 1), pair: makeGoodPair()))
                _ = router.route(to: play)
                if cycle == 19 {
                    // Ensure at least one open-period capture and playout delivery occurred even under pauses.
                    XCTAssertTrue(waitForCondition { admTx.recordedSamples.contains(openTag) && playNonZero.load() > 0 })
                } else {
                    usleep(8_000)
                }
            }

            stop.store(1)
            wg.wait()

            let deliveredSamples = admTx.recordedSamples
            XCTAssertFalse(deliveredSamples.contains(poisonTag), "C5: closed-period poison microphone samples leaked to WebRTC!")
            XCTAssertTrue(deliveredSamples.contains(openTag), "C5: open-period microphone samples must be delivered")
            XCTAssertEqual(playLeaks.load(), 0, "C5: physical playout pull leaked audio while rx authorization was closed!")
            XCTAssertGreaterThan(playNonZero.load(), 0, "C5: physical playout pull must deliver live audio during open periods")
            print("CONCURRENT_STRESS_C5 delivered=\(deliveredSamples.count) playNonZero=\(playNonZero.load()) playLeaks=\(playLeaks.load())")
        }

        var tracker = ReleaseWaitTracker()
        let res = tracker.waitUntilReleased(iteration: 0, label: "C5", limitSeconds: 15.0) {
            var pending: [String] = []
            if weakTx != nil { pending.append("tx") }
            if weakRx != nil { pending.append("rx") }
            if weakCap != nil { pending.append("cap") }
            if weakPlay != nil { pending.append("play") }
            if weakFanOut != nil { pending.append("fanOut") }
            if weakRouter != nil { pending.append("router") }
            if weakCapWorker != nil { pending.append("capWorker") }
            if weakPlayWorker != nil { pending.append("playWorker") }
            let c = PlayoutRouter.resourceCounters()
            if c.activeRoutes != 0 { pending.append("activeRoutes=\(c.activeRoutes)") }
            if c.concurrentDevicePulls != 0 { pending.append("pulls=\(c.concurrentDevicePulls)") }
            if !workerTIDs.isEmpty {
                let snap = ProcessResourceSnapshot.capture()
                if !workerTIDs.isDisjoint(with: snap.threadIDs) { pending.append("workerTIDAlive") }
            }
            return pending
        }
        XCTAssertTrue(res.released, "C5 teardown never released after \(String(format: "%.1f", res.waitedMs)) ms: \(res.remaining)")
    }

    // MARK: - 20,000 Cheap Interleaving Iterations with Per-Iteration Release & Process Resource Checks

    func test20000RandomInterleavingsAcrossAllConcurrencyPaths() throws {
        let totalIterations = 20_000
        let t0 = cmic_monotonic_now_ns()
        var rng = SeededRNG(seed: 0x2026_1230_F1A7_BEEF)
        let workerA = DispatchQueue(label: "Stress.Cheap.WorkerA", attributes: .concurrent)
        let workerB = DispatchQueue(label: "Stress.Cheap.WorkerB", attributes: .concurrent)

        let goodTxPair = makeGoodPair()
        let goodRxPair = makeGoodReceiverPrflxPair()
        let foreignPair = makeForeignPair()
        let frameSizes = [128, 192, 256, 320, 384, 480, 512]
        let outSampleCount = 480 * fmtOut48.channels
        let outBuf = UnsafeMutablePointer<Int16>.allocate(capacity: outSampleCount)
        defer { outBuf.deallocate() }
        let cacheLifetimeNs = CaptureRouteMachine.defaultCacheLifetimeNs
        let wallTsUs: Double = 1_700_000_000_000_000
        let boundaryCopy = sampleBoundary

        @inline(__always)
        func assertOutBufAllZero(_ context: String) {
            for k in 0..<outSampleCount {
                if outBuf[k] != 0 {
                    XCTFail("Non-zero sample \(outBuf[k]) leaked from playout while closed (\(context))")
                    return
                }
            }
        }

        // Warm up lazy process-wide singletons (ProcessRunClock, RouteUtilityQueues, GCD pools, Logger)
        // once before recording the start resource baseline.
        let preWarmResources = ProcessResourceSnapshot.capture()
        do {
            weak var warmFanOut: CaptureFanOut?
            weak var warmRouter: PlayoutRouter?
            weak var warmCapW: CaptureWorker?
            weak var warmPlayW: PlayoutWorker?
            var warmTIDs = Set<UInt64>()
            let warmCap = DirectPhysicalCapture()
            let warmOut = DirectPhysicalOutput()
            try autoreleasepool {
                let f = CaptureFanOut(stream: warmCap, assumeStreamInitiallyActive: true)
                let r = PlayoutRouter(output: warmOut)
                warmFanOut = f; warmRouter = r; warmCapW = f.worker; warmPlayW = r.worker
                #if DEBUG
                if f.workerThreadIDForTesting != 0 { warmTIDs.insert(f.workerThreadIDForTesting) }
                if r.workerThreadIDForTesting != 0 { warmTIDs.insert(r.workerThreadIDForTesting) }
                #endif
                let c = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
                let (tx, _) = try makeCheapSender(fanOut: f, clockNs: c)
                let (rx, _) = try makeCheapReceiver(router: r, clockNs: c)
                let g = DispatchGroup()
                for _ in 0..<2 {
                    g.enter(); workerA.async { g.leave() }
                    g.enter(); workerB.async { g.leave() }
                    g.enter(); DispatchQueue.global(qos: .default).async { g.leave() }
                    g.enter(); DispatchQueue.global(qos: .userInitiated).async { g.leave() }
                }
                _ = g.wait(timeout: .now() + .seconds(15))
                let sem1 = DispatchSemaphore(value: 0)
                let sem2 = DispatchSemaphore(value: 0)
                Task { sem1.signal() }
                Task { sem2.signal() }
                _ = sem1.wait(timeout: .now() + .seconds(15))
                _ = sem2.wait(timeout: .now() + .seconds(15))
                tx.close(); rx.close()
            }
            var warmTracker = ReleaseWaitTracker()
            let wr = warmTracker.waitUntilReleased(iteration: -1, label: "warmup", limitSeconds: 15.0) {
                var p: [String] = []
                if warmFanOut != nil { p.append("fanOut") }
                if warmRouter != nil { p.append("router") }
                if warmCapW != nil { p.append("capWorker") }
                if warmPlayW != nil { p.append("playWorker") }
                let snap = ProcessResourceSnapshot.capture()
                if snap.captureWorkerThreads > preWarmResources.captureWorkerThreads
                    || snap.playoutWorkerThreads > preWarmResources.playoutWorkerThreads {
                    p.append("workersAlive(cap=\(snap.captureWorkerThreads)/\(preWarmResources.captureWorkerThreads),play=\(snap.playoutWorkerThreads)/\(preWarmResources.playoutWorkerThreads))")
                }
                if !warmTIDs.isDisjoint(with: snap.threadIDs) { p.append("warmTIDAlive") }
                return p
            }
            XCTAssertTrue(wr.released, "Warmup never released: \(wr.remaining)")
        }

        let baselineResources = ProcessResourceSnapshot.capture()
        let baselineCounters = PlayoutRouter.resourceCounters()
        #if DEBUG
        let baselineRegistryEntries: Int? = PhysicalBindingRegistry.shared.entryCountForTesting
        #else
        let baselineRegistryEntries: Int? = nil
        #endif

        var countsByTemplate = [Int](repeating: 0, count: 12)
        var linkReleaseTracker = ReleaseWaitTracker()
        var workerReleaseTracker = ReleaseWaitTracker()
        var shutDownWorkerTIDs = Set<UInt64>()
        var workerLifecycleCount = 0
        var totalClosedProbesChecked: Int64 = 0
        var totalRouteSwitches: Int64 = 0
        var totalMuteToggles: Int64 = 0

        // Current active physical stream/output + CaptureFanOut + PlayoutRouter; rotated at iter 0,
        // every 100 iterations, and after the final iteration (~201 full worker-pair lifecycles =
        // ~402 spawned/joined RT worker threads and ~402 Mach semaphores).
        var physCap = DirectPhysicalCapture()
        var physOut = DirectPhysicalOutput()
        var fanOutOpt: CaptureFanOut?
        var routerOpt: PlayoutRouter?
        weak var weakCurFanOut: CaptureFanOut?
        weak var weakCurRouter: PlayoutRouter?
        weak var weakCurCapWorker: CaptureWorker?
        weak var weakCurPlayWorker: PlayoutWorker?
        weak var weakCurCapRing: CaptureRingBox?
        weak var weakCurPlayRing: PlayoutRingBox?
        var curWorkerTIDs = Set<UInt64>()

        func ensureWorkers() -> (CaptureFanOut, PlayoutRouter) {
            if let f = fanOutOpt, let r = routerOpt { return (f, r) }
            physCap = DirectPhysicalCapture()
            physOut = DirectPhysicalOutput()
            let f = CaptureFanOut(stream: physCap, assumeStreamInitiallyActive: true)
            let r = PlayoutRouter(output: physOut)
            physOut.onStreamEvent?(.willStart(StreamTiming(fmtOut48, buffer: 0.01, latency: 0), onDevice: true))
            fanOutOpt = f; routerOpt = r
            weakCurFanOut = f; weakCurRouter = r
            weakCurCapWorker = f.worker; weakCurPlayWorker = r.worker
            weakCurCapRing = f.worker.ringBox; weakCurPlayRing = r.worker.ringBox
            curWorkerTIDs.removeAll(keepingCapacity: true)
            #if DEBUG
            if f.workerThreadIDForTesting != 0 {
                curWorkerTIDs.insert(f.workerThreadIDForTesting)
                shutDownWorkerTIDs.insert(f.workerThreadIDForTesting)
            }
            if r.workerThreadIDForTesting != 0 {
                curWorkerTIDs.insert(r.workerThreadIDForTesting)
                shutDownWorkerTIDs.insert(r.workerThreadIDForTesting)
            }
            #endif
            return (f, r)
        }

        @discardableResult
        func teardownAndVerifyWorkers(iteration: Int) -> Bool {
            guard fanOutOpt != nil || routerOpt != nil else { return true }
            autoreleasepool {
                fanOutOpt = nil
                routerOpt = nil
            }
            workerLifecycleCount += 1
            let tidsToCheck = curWorkerTIDs
            let res = workerReleaseTracker.waitUntilReleased(iteration: iteration, label: "worker-lifecycle", limitSeconds: 15.0) {
                var pending: [String] = []
                if weakCurFanOut != nil { pending.append("fanOut") }
                if weakCurRouter != nil { pending.append("router") }
                if weakCurCapWorker != nil { pending.append("capWorker") }
                if weakCurPlayWorker != nil { pending.append("playWorker") }
                if weakCurCapRing != nil { pending.append("capRing") }
                if weakCurPlayRing != nil { pending.append("playRing") }
                let c = PlayoutRouter.resourceCounters()
                if c.installedBindings != baselineCounters.installedBindings {
                    pending.append("installedBindings=\(c.installedBindings)")
                }
                if c.activeRoutes != 0 { pending.append("activeRoutes=\(c.activeRoutes)") }
                if c.concurrentDevicePulls != 0 { pending.append("concurrentPulls=\(c.concurrentDevicePulls)") }
                #if DEBUG
                if let baseReg = baselineRegistryEntries {
                    let curReg = PhysicalBindingRegistry.shared.entryCountForTesting
                    if curReg != baseReg { pending.append("bindingRegistry=\(curReg)") }
                }
                #endif
                if pending.isEmpty {
                    let snap = ProcessResourceSnapshot.capture()
                    if snap.captureWorkerThreads != baselineResources.captureWorkerThreads {
                        pending.append("capWorkerThreads=\(snap.captureWorkerThreads)!=baseline(\(baselineResources.captureWorkerThreads))")
                    }
                    if snap.playoutWorkerThreads != baselineResources.playoutWorkerThreads {
                        pending.append("playWorkerThreads=\(snap.playoutWorkerThreads)!=baseline(\(baselineResources.playoutWorkerThreads))")
                    }
                    if !tidsToCheck.isEmpty && !tidsToCheck.isDisjoint(with: snap.threadIDs) {
                        pending.append("shutDownWorkerTIDStillAlive")
                    }
                }
                return pending
            }
            curWorkerTIDs.removeAll(keepingCapacity: true)
            if !res.released {
                XCTFail("NEVER RELEASED worker lifecycle at iter \(iteration) after \(String(format: "%.1f", res.waitedMs)) ms: \(res.remaining)")
                return false
            }
            return true
        }

        defer {
            fanOutOpt = nil
            routerOpt = nil
        }

        for i in 0..<totalIterations {
            var iterationFailed = false
            try autoreleasepool {
                let (fanOut, router) = ensureWorkers()
                let curPhysCap = physCap
                let curPhysOut = physOut
                let fmtIn48Local = fmtIn48
                let template = rng.nextInt(upperBound: 12)
                countsByTemplate[template] += 1
                let frames = frameSizes[rng.nextInt(upperBound: frameSizes.count)]
                let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: UInt64(100_000_000_000 + i * 1_000_000_000))

            weak var weakSenderA: RTCLink?
            weak var weakSenderB: RTCLink?
            weak var weakReceiverA: RTCLink?
            weak var weakReceiverB: RTCLink?
            weak var weakCapA: CaptureDeviceAdapter?
            weak var weakCapB: CaptureDeviceAdapter?
            weak var weakPlayA: PlayoutDeviceAdapter?
            weak var weakPlayB: PlayoutDeviceAdapter?
            weak var weakCapHandleA: RouteConsumerHandle?
            weak var weakCapHandleB: RouteConsumerHandle?
            weak var weakPlayHandleA: RouteConsumerHandle?
            weak var weakPlayHandleB: RouteConsumerHandle?
            weak var weakAdmTxA: FakeADMDelegate?
            weak var weakAdmRxA: FakeADMDelegate?

            try autoreleasepool {
                switch template {
                case 0:
                    // Template 0: Monotonic freshness + mute + suspend (recheck/ICE/pair-change) + forward/backward clock jumps + recovery.
                    let rxSnapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs)
                    let (rx, admRx) = try makeCheapReceiver(router: router, clockNs: clockNs, statsProvider: { rxSnapBox.withLock { $0 } })
                    weakSenderA = tx; weakReceiverA = rx
                    weakCapA = tx.captureAdapter; weakPlayA = rx.playoutAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakPlayHandleA = rx.playoutAdapter?.handle
                    weakAdmTxA = admTx; weakAdmRxA = admRx
                    defer { tx.close(); rx.close() }

                    // Pre-verify closed probe: zero audio leaves!
                    curPhysCap.muted = false
                    curPhysCap.push(sampleValue: 2468, frames: frames, format: fmtIn48)
                    memset(outBuf, 0x33, outSampleCount * MemoryLayout<Int16>.size)
                    curPhysOut.pull(outBuf, frames: 480, format: fmtOut48)
                    assertOutBufAllZero("iter \(i) pre-verify")
                    totalClosedProbesChecked += 2

                    // Verify + route + mute toggle
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)
                    XCTAssertTrue(rx.isAudioGateOpen)
                    XCTAssertEqual(router.route(to: rx.playoutAdapter), .switched)
                    totalRouteSwitches += 1

                    curPhysCap.muted = true
                    totalMuteToggles += 1
                    curPhysCap.push(sampleValue: 2468, frames: frames, format: fmtIn48)
                    curPhysCap.muted = false
                    totalMuteToggles += 1

                    let outstandingTx = tx.beginStatisticsCollectionForTesting()
                    let outstandingRx = rx.beginStatisticsCollectionForTesting()

                    // Suspend via random cause: path change, ICE drop, or pair change.
                    let revTimeNs = clockNs.withLock { $0 += 10_000_000; return $0 }
                    let cause = rng.nextInt(upperBound: 3)
                    if cause == 0 {
                        tx.recheckBoundary(); rx.recheckBoundary()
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
                    XCTAssertFalse(tx.isAudioGateOpen, "iter \(i): tx still open after suspend")
                    XCTAssertFalse(rx.isAudioGateOpen, "iter \(i): rx still open after suspend")

                    tx.flushWorkQueueSyncForTesting(); rx.flushWorkQueueSyncForTesting()

                    // Stale pre-revocation & pre-cache-expiry reports with +1h wall clock jump rejected!
                    let jumpForward = wallTsUs + 3_600_000_000
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpForward, pair: goodTxPair), collection: outstandingTx)
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpForward, pair: goodRxPair), collection: outstandingRx)

                    let preExpiryOffset: UInt64 = rng.nextBool() ? (cacheLifetimeNs - 1) : cacheLifetimeNs
                    clockNs.withLock { $0 = revTimeNs + preExpiryOffset }
                    let preExpiryRx = makeSnapshot(timestampUs: jumpForward, pair: goodRxPair, rxPackets: 99)
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpForward, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(preExpiryRx)
                    XCTAssertFalse(tx.isAudioGateOpen)
                    XCTAssertFalse(rx.isAudioGateOpen)

                    if (i & 3) == 0 {
                        rxSnapBox.withLock { $0 = preExpiryRx }
                        let fetchDone = DispatchSemaphore(value: 0)
                        let gotNil = RTAtomicInt32(0)
                        Task {
                            if await rx.fetchStatistics() == nil { gotNil.store(1) }
                            fetchDone.signal()
                        }
                        XCTAssertEqual(fetchDone.wait(timeout: .now() + .seconds(10)), .success)
                        XCTAssertEqual(gotNil.load(), 1, "iter \(i): fetchStatistics must return nil in cache window")
                        XCTAssertEqual(rx.receivedAudioPackets, 0)
                    }

                    memset(outBuf, 0x77, outSampleCount * MemoryLayout<Int16>.size)
                    curPhysOut.pull(outBuf, frames: 480, format: fmtOut48)
                    assertOutBufAllZero("iter \(i) during suspend")
                    totalClosedProbesChecked += 1

                    // Restore ICE if dropped & recover at exact freshnessDeadlineNs + 1 with -24h wall clock jump!
                    if cause == 1 {
                        tx.injectIceConnectionStateForTesting(.connected)
                        rx.injectIceConnectionStateForTesting(.connected)
                        tx.flushWorkQueueSyncForTesting(); rx.flushWorkQueueSyncForTesting()
                    }
                    let readyNs = max(tx.freshnessDeadlineNsForTesting, rx.freshnessDeadlineNsForTesting) + 1
                    clockNs.withLock { $0 = max($0, readyNs) }
                    let jumpBack = rng.nextBool() ? (wallTsUs - 86_400_000_000) : 1_000.0
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpBack, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: jumpBack, pair: goodRxPair))
                    XCTAssertTrue(tx.isAudioGateOpen, "iter \(i): tx did not recover")
                    XCTAssertTrue(rx.isAudioGateOpen, "iter \(i): rx did not recover")

                case 1:
                    // Template 1: Unified stats path mismatch across direct, periodic poll, and public fetchStatistics().
                    let badSnapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
                    let (rx, admRx) = try makeCheapReceiver(router: router, clockNs: clockNs, statsProvider: { badSnapBox.withLock { $0 } })
                    weakReceiverA = rx; weakPlayA = rx.playoutAdapter
                    weakPlayHandleA = rx.playoutAdapter?.handle; weakAdmRxA = admRx
                    defer { rx.close() }

                    let emittedPackets = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
                    rx.onEvent = { ev in
                        if case .packets(let n) = ev { emittedPackets.withLock { $0.append(n) } }
                    }

                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair, rxPackets: 5))
                    XCTAssertEqual(rx.receivedAudioPackets, 5)
                    XCTAssertEqual(router.route(to: rx.playoutAdapter), .switched)
                    totalRouteSwitches += 1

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
                        rx.processStatisticsSnapshotForTesting(badSnap)
                    } else if pathChoice == 1 {
                        rx.triggerPeriodicStatsPollForTesting()
                        XCTAssertTrue(waitForCondition(timeoutSeconds: 10.0) { rx.isClosed })
                    } else {
                        let fetchDone = DispatchSemaphore(value: 0)
                        let gotNil = RTAtomicInt32(0)
                        Task {
                            if await rx.fetchStatistics() == nil { gotNil.store(1) }
                            fetchDone.signal()
                        }
                        XCTAssertEqual(fetchDone.wait(timeout: .now() + .seconds(10)), .success)
                        XCTAssertEqual(gotNil.load(), 1)
                    }

                    XCTAssertTrue(rx.isClosed, "iter \(i): mismatch must close link")
                    XCTAssertEqual(rx.boundaryViolationCount, 1)
                    XCTAssertEqual(rx.receivedAudioPackets, 5)
                    XCTAssertFalse(emittedPackets.withLock { $0.contains(77) })
                    memset(outBuf, 0x44, outSampleCount * MemoryLayout<Int16>.size)
                    curPhysOut.pull(outBuf, frames: 480, format: fmtOut48)
                    assertOutBufAllZero("iter \(i) after stats mismatch")
                    totalClosedProbesChecked += 1

                case 2:
                    // Template 2: Stage 2 overlapping sender & receiver links (saturating both slots),
                    // route switch A -> B -> nil, mute across switch, revoke/close A while B stays live, close B.
                    let (txA, admTxA) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs, requireExplicitGate: true)
                    let (txB, _) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs, requireExplicitGate: true)
                    let (rxA, admRxA) = try makeCheapReceiver(router: router, clockNs: clockNs, fillValue: 1111)
                    let (rxB, _) = try makeCheapReceiver(router: router, clockNs: clockNs, fillValue: 2222)
                    weakSenderA = txA; weakSenderB = txB; weakReceiverA = rxA; weakReceiverB = rxB
                    weakCapA = txA.captureAdapter; weakCapB = txB.captureAdapter
                    weakPlayA = rxA.playoutAdapter; weakPlayB = rxB.playoutAdapter
                    weakCapHandleA = txA.captureAdapter?.handle; weakCapHandleB = txB.captureAdapter?.handle
                    weakPlayHandleA = rxA.playoutAdapter?.handle; weakPlayHandleB = rxB.playoutAdapter?.handle
                    weakAdmTxA = admTxA; weakAdmRxA = admRxA
                    defer { txA.close(); txB.close(); rxA.close(); rxB.close() }

                    XCTAssertEqual(fanOut.attachedConsumerCount, 2)
                    XCTAssertNil(fanOut.makeAdapter(), "iter \(i): 3rd capture consumer must be rejected while both slots full")
                    XCTAssertNil(router.makeAdapter(), "iter \(i): 3rd playout consumer must be rejected while both slots full")

                    txA.setGate(true); txB.setGate(true)
                    txA.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    txB.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    rxA.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    rxB.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))

                    XCTAssertEqual(router.route(to: rxA.playoutAdapter), .switched)
                    totalRouteSwitches += 1
                    curPhysCap.muted = rng.nextBool(); totalMuteToggles += 1
                    curPhysCap.push(sampleValue: 1000, frames: frames, format: fmtIn48)
                    curPhysOut.pull(outBuf, frames: 256, format: fmtOut48)

                    // Warm route switch A -> B
                    XCTAssertEqual(router.route(to: rxB.playoutAdapter), .switched)
                    totalRouteSwitches += 1
                    XCTAssertTrue(router.routedAdapter === rxB.playoutAdapter)

                    // Suspend/revoke & close A while B remains live!
                    if rng.nextBool() {
                        txA.invalidateBoundary(); rxA.invalidateBoundary()
                    } else {
                        txA.setGate(false); rxA.recheckBoundary(); txA.close(); rxA.close()
                    }
                    XCTAssertTrue(txB.isAudioGateOpen)
                    XCTAssertTrue(rxB.isAudioGateOpen)
                    XCTAssertTrue(router.routedAdapter === rxB.playoutAdapter)

                    // Clear route & close B
                    XCTAssertEqual(router.route(to: nil), .cleared)
                    totalRouteSwitches += 1
                    XCTAssertNil(router.routedAdapter)
                    curPhysCap.muted = false
                    txB.close(); rxB.close()

                case 3:
                    // Template 3: Concurrent external gate + mute + suspend + physical callbacks on workerA/workerB.
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs, requireExplicitGate: true)
                    let (rx, admRx) = try makeCheapReceiver(router: router, clockNs: clockNs)
                    weakSenderA = tx; weakReceiverA = rx
                    weakCapA = tx.captureAdapter; weakPlayA = rx.playoutAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakPlayHandleA = rx.playoutAdapter?.handle
                    weakAdmTxA = admTx; weakAdmRxA = admRx
                    defer { tx.close(); rx.close() }

                    let snapTx = makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair)
                    let snapRx = makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair)
                    let g = DispatchGroup()
                    g.enter()
                    workerA.async {
                        tx.setGate(true)
                        curPhysCap.muted = true
                        curPhysCap.push(sampleValue: 777, frames: frames, format: fmtIn48Local)
                        tx.setGate(false)
                        g.leave()
                    }
                    g.enter()
                    workerB.async {
                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(snapTx)
                        rx.evaluateBoundarySnapshotSyncForTesting(snapRx)
                        _ = router.route(to: rx.playoutAdapter)
                        rx.recheckBoundary()
                        g.leave()
                    }
                    XCTAssertEqual(g.wait(timeout: .now() + .seconds(10)), .success)
                    totalMuteToggles += 1; totalRouteSwitches += 1
                    curPhysCap.muted = false

                    tx.flushWorkQueueSyncForTesting(); rx.flushWorkQueueSyncForTesting()
                    tx.setGate(true)
                    clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 20_000, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 20_000, pair: goodRxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)
                    XCTAssertTrue(rx.isAudioGateOpen)

                case 4:
                    // Template 4: Concurrent multi-threaded close() with teardown suspension + reentrant callback close!
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs)
                    let (rx, admRx) = try makeCheapReceiver(router: router, clockNs: clockNs)
                    weakSenderA = tx; weakReceiverA = rx
                    weakCapA = tx.captureAdapter; weakPlayA = rx.playoutAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakPlayHandleA = rx.playoutAdapter?.handle
                    weakAdmTxA = admTx; weakAdmRxA = admRx

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    _ = router.route(to: rx.playoutAdapter)
                    totalRouteSwitches += 1

                    tx.onEvent = { [weak tx] ev in if case .closed = ev { tx?.close(reason: .cancelled) } }
                    rx.onEvent = { [weak rx] ev in if case .closed = ev { rx?.close(reason: .cancelled) } }

                    let enteredClosing = DispatchSemaphore(value: 0)
                    let releaseClosing = DispatchSemaphore(value: 0)
                    tx.testingHookDuringTeardownBeforeFinish = {
                        enteredClosing.signal()
                        _ = releaseClosing.wait(timeout: .now() + .seconds(10))
                    }
                    let c1Done = DispatchSemaphore(value: 0)
                    workerA.async { tx.close(reason: .cancelled); c1Done.signal() }
                    XCTAssertEqual(enteredClosing.wait(timeout: .now() + .seconds(10)), .success)

                    XCTAssertEqual(tx.closeState, .closing)
                    XCTAssertFalse(tx.isClosed)
                    XCTAssertFalse(tx.isAudioGateOpen)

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
                    for _ in 0..<2 { sched_yield() }
                    XCTAssertEqual(otherReturned.load(), 0, "iter \(i): concurrent close() returned early")

                    releaseClosing.signal()
                    XCTAssertEqual(c1Done.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(othersGroup.wait(timeout: .now() + .seconds(10)), .success)
                    tx.testingHookDuringTeardownBeforeFinish = nil
                    XCTAssertEqual(tx.closeState, .closed)

                    let rxEntered = DispatchSemaphore(value: 0)
                    let rxRelease = DispatchSemaphore(value: 0)
                    rx.testingHookDuringTeardownBeforeFinish = {
                        rxEntered.signal()
                        _ = rxRelease.wait(timeout: .now() + .seconds(10))
                    }
                    let rxC1 = DispatchSemaphore(value: 0)
                    workerA.async { rx.close(reason: .cancelled); rxC1.signal() }
                    XCTAssertEqual(rxEntered.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(rx.closeState, .closing)
                    XCTAssertFalse(rx.isAudioGateOpen)
                    memset(outBuf, 0x22, outSampleCount * MemoryLayout<Int16>.size)
                    curPhysOut.pull(outBuf, frames: 480, format: fmtOut48)
                    assertOutBufAllZero("iter \(i) during rx .closing")
                    totalClosedProbesChecked += 1

                    let rxOthers = DispatchGroup()
                    for _ in 0..<2 {
                        rxOthers.enter()
                        workerB.async { rx.close(reason: .cancelled); rxOthers.leave() }
                    }
                    rxRelease.signal()
                    XCTAssertEqual(rxC1.wait(timeout: .now() + .seconds(10)), .success)
                    XCTAssertEqual(rxOthers.wait(timeout: .now() + .seconds(10)), .success)
                    rx.testingHookDuringTeardownBeforeFinish = nil
                    XCTAssertEqual(rx.closeState, .closed)

                case 5:
                    // Template 5: Stream & output stop/start + 44.1<->48 kHz format changes interleaved with attach/verify/close.
                    let targetFmt = rng.nextBool() ? fmtIn44 : fmtIn48
                    let newTiming = StreamTiming(targetFmt, buffer: Double(frames) / targetFmt.sampleRate, latency: 0.005)
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs)
                    let (rx, admRx) = try makeCheapReceiver(router: router, clockNs: clockNs)
                    weakSenderA = tx; weakReceiverA = rx
                    weakCapA = tx.captureAdapter; weakPlayA = rx.playoutAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakPlayHandleA = rx.playoutAdapter?.handle
                    weakAdmTxA = admTx; weakAdmRxA = admRx
                    defer {
                        tx.close(); rx.close()
                        fanOut.handleStreamEvent(.willStart(StreamTiming(fmtIn48, buffer: 0.01, latency: 0), onDevice: true))
                        curPhysOut.onStreamEvent?(.willStart(StreamTiming(fmtOut48, buffer: 0.01, latency: 0), onDevice: true))
                    }

                    fanOut.handleStreamEvent(.willStop)
                    curPhysOut.onStreamEvent?(.willStop)
                    fanOut.handleStreamEvent(.willStart(newTiming, onDevice: true))
                    curPhysOut.onStreamEvent?(.willStart(StreamTiming(fmtOut48, buffer: 0.01, latency: 0), onDevice: true))

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                    XCTAssertEqual(tx.captureAdapter?.deviceInputSampleRate, targetFmt.sampleRate)
                    _ = router.route(to: rx.playoutAdapter)
                    totalRouteSwitches += 1
                    curPhysCap.push(sampleValue: 555, frames: frames, format: targetFmt)
                    curPhysOut.pull(outBuf, frames: 256, format: fmtOut48)

                case 6:
                    // Template 6: Stalled coalescing native stats collection across revocation + overlapping poll & fetchStatistics().
                    let coalescer = StressCoalescingNativeStats()
                    let (rx, admRx) = try makeCheapReceiver(
                        router: router,
                        clockNs: clockNs,
                        nativeStatsRequester: { reqID, completion in coalescer.request(reqID, completion: completion) }
                    )
                    weakReceiverA = rx; weakPlayA = rx.playoutAdapter
                    weakPlayHandleA = rx.playoutAdapter?.handle; weakAdmRxA = admRx
                    defer { rx.close() }

                    coalescer.setSnapshot(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair, rxPackets: 10))
                    coalescer.holdNextCollections(1)
                    let startKind = rng.nextInt(upperBound: 2)
                    let deadFetchDone = DispatchSemaphore(value: 0)
                    let deadFetchGotNil = RTAtomicInt32(0)
                    if startKind == 0 {
                        rx.triggerPeriodicStatsPollForTesting()
                    } else {
                        Task {
                            if await rx.fetchStatistics() == nil { deadFetchGotNil.store(1) }
                            deadFetchDone.signal()
                        }
                    }
                    XCTAssertTrue(coalescer.waitForCollectionStart(), "iter \(i): stalled native request #1 did not start")

                    clockNs.withLock { $0 += 10_000_000 }
                    rx.recheckBoundary()
                    rx.flushWorkQueueSyncForTesting()

                    clockNs.withLock { $0 += cacheLifetimeNs + 20_000_000 }
                    let postIsForeign = rng.nextBool()
                    coalescer.setSnapshot(makeSnapshot(
                        timestampUs: wallTsUs + 90_000,
                        pair: postIsForeign ? foreignPair : goodRxPair,
                        rxPackets: postIsForeign ? 99 : 42
                    ))

                    rx.triggerPeriodicStatsPollForTesting()
                    let freshFetchDone = DispatchSemaphore(value: 0)
                    let freshFetchPkts = RTAtomicInt64(-1)
                    let fetchSubmitted = DispatchSemaphore(value: 0)
                    Task {
                        fetchSubmitted.signal()
                        let res = await rx.fetchStatistics()
                        freshFetchPkts.store(res.map { Int64($0.inboundAudioPacketsReceived) } ?? -2)
                        freshFetchDone.signal()
                    }
                    _ = fetchSubmitted.wait(timeout: .now() + .seconds(15))
                    rx.flushWorkQueueSyncForTesting()

                    XCTAssertEqual(coalescer.totalNativeRequests, 1)
                    XCTAssertEqual(coalescer.coalescedOverlapCount, 0)
                    XCTAssertFalse(rx.isBoundaryVerified)

                    coalescer.releaseHeldCollection()
                    if startKind == 1 {
                        XCTAssertEqual(deadFetchDone.wait(timeout: .now() + .seconds(15)), .success)
                        XCTAssertEqual(deadFetchGotNil.load(), 1)
                    }
                    XCTAssertEqual(freshFetchDone.wait(timeout: .now() + .seconds(15)), .success)
                    XCTAssertEqual(coalescer.coalescedOverlapCount, 0)
                    XCTAssertEqual(coalescer.maxConcurrentNative, 1)
                    XCTAssertEqual(rx.maxConcurrentNativeStatsRequestsForTesting, 1)
                    XCTAssertGreaterThanOrEqual(rx.discardedDeadStatsCountForTesting, 1)

                    if postIsForeign {
                        XCTAssertEqual(freshFetchPkts.load(), -2)
                        XCTAssertTrue(waitForCondition { rx.isClosed })
                        XCTAssertEqual(rx.boundaryViolationCount, 1)
                        XCTAssertEqual(rx.receivedAudioPackets, 0)
                    } else {
                        XCTAssertEqual(freshFetchPkts.load(), 42)
                        XCTAssertTrue(rx.isBoundaryVerified)
                        XCTAssertEqual(rx.receivedAudioPackets, 42)
                    }

                case 7:
                    // Template 7: `recheckBoundary()` vs periodic polling ordering + superseded invalidation drop.
                    let goodSnap = makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair)
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs, statsProvider: { goodSnap })
                    weakSenderA = tx; weakCapA = tx.captureAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakAdmTxA = admTx
                    defer { tx.close() }

                    let eventsLock = OSAllocatedUnfairLock<[LinkBoundary?]>(initialState: [])
                    let thirdSem = DispatchSemaphore(value: 0)
                    tx.onEvent = { ev in
                        if case .transport(_, _, let sel) = ev {
                            let c = eventsLock.withLock { list -> Int in list.append(sel); return list.count }
                            if c == 3 { thirdSem.signal() }
                        }
                    }

                    tx.evaluateBoundarySnapshotSyncForTesting(goodSnap)
                    XCTAssertTrue(tx.isAudioGateOpen)

                    let paused = DispatchSemaphore(value: 0)
                    let release = DispatchSemaphore(value: 0)
                    tx.testingHookBeforeEnqueueRecheckWork = {
                        paused.signal()
                        _ = release.wait(timeout: .now() + .seconds(15))
                    }
                    let recheckDone = DispatchSemaphore(value: 0)
                    workerA.async {
                        clockNs.withLock { $0 += 10_000_000 }
                        tx.recheckBoundary()
                        recheckDone.signal()
                    }
                    XCTAssertEqual(paused.wait(timeout: .now() + .seconds(15)), .success)

                    clockNs.withLock { $0 += cacheLifetimeNs + 15_000_000 }
                    tx.triggerPeriodicStatsPollForTesting()
                    tx.flushWorkQueueSyncForTesting()
                    XCTAssertFalse(tx.isBoundaryVerified, "iter \(i): polling reverified ahead of pending recheck!")

                    release.signal()
                    XCTAssertEqual(recheckDone.wait(timeout: .now() + .seconds(15)), .success)
                    tx.testingHookBeforeEnqueueRecheckWork = nil

                    XCTAssertEqual(thirdSem.wait(timeout: .now() + .seconds(15)), .success)
                    tx.flushWorkQueueSyncForTesting()
                    tx.injectSupersededInvalidationNoticeForTesting(epoch: tx.currentAuthEpochForTesting)
                    XCTAssertGreaterThanOrEqual(tx.supersededInvalidationDropCountForTesting, 1)
                    XCTAssertEqual(eventsLock.withLock { $0 }, [boundaryCopy, nil, boundaryCopy])

                case 8:
                    // Template 8: Steady-state consent-ping `in-progress` exception + narrow rejections.
                    let inProgressTxPair = SelectedCandidatePairSnapshot(
                        localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                        localCandidateType: "host", localNetworkType: "vpn",
                        remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                        remoteCandidateType: "host", state: "in-progress", nominated: true, currentRoundTripTimeMs: 2.0
                    )
                    let snapBox = OSAllocatedUnfairLock<RTCStatisticsSnapshot?>(initialState: nil)
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs, statsProvider: { snapBox.withLock { $0 } })
                    weakSenderA = tx; weakCapA = tx.captureAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakAdmTxA = admTx
                    defer { tx.close() }

                    // Initial auth must reject in-progress
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: inProgressTxPair))
                    XCTAssertFalse(tx.isBoundaryVerified)

                    // Legitimate verify with succeeded
                    clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)

                    // Steady-state consent ping `in-progress` on same nominated pair succeeds
                    let consentSnap = makeSnapshot(timestampUs: wallTsUs + 5_000, pair: inProgressTxPair)
                    snapBox.withLock { $0 = consentSnap }
                    let fetchDone = DispatchSemaphore(value: 0)
                    let fetchOK = RTAtomicInt32(0)
                    Task {
                        if await tx.fetchStatistics() != nil { fetchOK.store(1) }
                        fetchDone.signal()
                    }
                    XCTAssertEqual(fetchDone.wait(timeout: .now() + .seconds(15)), .success)
                    XCTAssertEqual(fetchOK.load(), 1)
                    XCTAssertTrue(tx.isBoundaryVerified)

                    // Narrow rejection: unnominated / post-revocation / ICE failed
                    let sub = rng.nextInt(upperBound: 3)
                    if sub == 0 {
                        let unnominated = SelectedCandidatePairSnapshot(
                            localAddress: sampleBoundary.localAddress, localPort: 51_000, localProtocol: "udp",
                            localCandidateType: "host", localNetworkType: "vpn",
                            remoteAddress: sampleBoundary.remoteAddress, remotePort: 52_000, remoteProtocol: "udp",
                            remoteCandidateType: "host", state: "in-progress", nominated: false, currentRoundTripTimeMs: 2.0
                        )
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 10_000, pair: unnominated))
                        XCTAssertFalse(tx.isBoundaryVerified)
                    } else if sub == 1 {
                        clockNs.withLock { $0 += 10_000_000 }
                        tx.recheckBoundary(); tx.flushWorkQueueSyncForTesting()
                        clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 10_000, pair: inProgressTxPair))
                        XCTAssertFalse(tx.isBoundaryVerified)
                    } else {
                        tx.injectIceConnectionStateForTesting(.disconnected); tx.flushWorkQueueSyncForTesting()
                        XCTAssertFalse(tx.isBoundaryVerified)
                        tx.injectIceConnectionStateForTesting(.failed); tx.flushWorkQueueSyncForTesting()
                        XCTAssertTrue(waitForCondition { tx.isClosed })
                    }

                case 9:
                    // Template 9: Boundary violation close (foreign pair / wrong cert / invalidateBoundary) preserving `.boundaryViolation`.
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs)
                    weakSenderA = tx; weakCapA = tx.captureAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakAdmTxA = admTx
                    defer { tx.close() }

                    let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
                    tx.onEvent = { ev in if case .closed(let r) = ev { closedReasons.withLock { $0.append(r) } } }

                    tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                    XCTAssertTrue(tx.isAudioGateOpen)

                    let trigKind = rng.nextInt(upperBound: 3)
                    if trigKind == 0 {
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 5_000, pair: foreignPair))
                    } else if trigKind == 1 {
                        tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 5_000, pair: goodTxPair, remoteFP: wrongFP))
                    } else {
                        tx.invalidateBoundary()
                    }
                    XCTAssertEqual(tx.closeState, .closed)
                    XCTAssertEqual(tx.boundaryViolationCount, 1)
                    XCTAssertEqual(closedReasons.withLock { $0 }, [.boundaryViolation])
                    XCTAssertEqual(fanOut.attachedConsumerCount, 0)

                case 10:
                    // Template 10: Missing native stats completion triggers per-request monotonic watchdog -> `.closed(.unavailable)`.
                    let dropCompletion = (rng.nextInt(upperBound: 5) == 0)
                    let nativeCount = RTAtomicInt32(0)
                    let reqStarted = DispatchSemaphore(value: 0)
                    let goodRxSnap = makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair, rxPackets: 19)
                    let (rx, admRx) = try makeCheapReceiver(
                        router: router,
                        clockNs: clockNs,
                        statsRequestTimeoutNs: dropCompletion ? 2_000_000 : 15_000_000_000,
                        nativeStatsRequester: { _, completion in
                            _ = nativeCount.addAndFetch(1)
                            reqStarted.signal()
                            if !dropCompletion {
                                DispatchQueue.global(qos: .default).async { completion(goodRxSnap) }
                            }
                        }
                    )
                    weakReceiverA = rx; weakPlayA = rx.playoutAdapter
                    weakPlayHandleA = rx.playoutAdapter?.handle; weakAdmRxA = admRx
                    defer { rx.close() }

                    let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
                    rx.onEvent = { ev in if case .closed(let r) = ev { closedReasons.withLock { $0.append(r) } } }

                    let fetchDone1 = DispatchSemaphore(value: 0)
                    let gotSnap1 = RTAtomicInt32(0)
                    Task {
                        if await rx.fetchStatistics() != nil { gotSnap1.store(1) }
                        fetchDone1.signal()
                    }
                    XCTAssertEqual(reqStarted.wait(timeout: .now() + .seconds(15)), .success)

                    if dropCompletion {
                        if rng.nextBool() {
                            clockNs.withLock { $0 += 10_000_000 }
                            rx.recheckBoundary()
                        }
                        let fetchDone2 = DispatchSemaphore(value: 0)
                        let gotSnap2 = RTAtomicInt32(0)
                        Task {
                            if await rx.fetchStatistics() != nil { gotSnap2.store(1) }
                            fetchDone2.signal()
                        }
                        XCTAssertEqual(fetchDone1.wait(timeout: .now() + .seconds(15)), .success)
                        XCTAssertEqual(fetchDone2.wait(timeout: .now() + .seconds(15)), .success)
                        XCTAssertEqual(gotSnap1.load(), 0)
                        XCTAssertEqual(gotSnap2.load(), 0)
                        XCTAssertTrue(waitForCondition { rx.isClosed })
                        XCTAssertEqual(closedReasons.withLock { $0 }, [.unavailable])
                        XCTAssertEqual(nativeCount.load(), 1)
                    } else {
                        XCTAssertEqual(fetchDone1.wait(timeout: .now() + .seconds(15)), .success)
                        XCTAssertEqual(gotSnap1.load(), 1)
                        XCTAssertFalse(rx.isClosed)
                    }

                default:
                    // Template 11: Random multi-op chaos (create, stage 2nd consumer, mute, switch route,
                    // suspend, revoke, stale token, stream restart, physical callbacks, concurrent multi-thread close).
                    let (tx, admTx) = try makeCheapSender(fanOut: fanOut, clockNs: clockNs, requireExplicitGate: true)
                    let (rx, admRx) = try makeCheapReceiver(router: router, clockNs: clockNs)
                    weakSenderA = tx; weakReceiverA = rx
                    weakCapA = tx.captureAdapter; weakPlayA = rx.playoutAdapter
                    weakCapHandleA = tx.captureAdapter?.handle; weakPlayHandleA = rx.playoutAdapter?.handle
                    weakAdmTxA = admTx; weakAdmRxA = admRx

                    var activeFmt = fmtIn48
                    let ops = 4 + rng.nextInt(upperBound: 6)
                    for _ in 0..<ops {
                        switch rng.nextInt(upperBound: 9) {
                        case 0:
                            clockNs.withLock { $0 += cacheLifetimeNs + 10_000_000 }
                            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodTxPair))
                            rx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs, pair: goodRxPair))
                        case 1:
                            clockNs.withLock { $0 += 10_000_000 }
                            tx.recheckBoundary(); rx.recheckBoundary()
                        case 2:
                            let staleTx = StatisticsCollectionToken(
                                epoch: max(0, tx.currentAuthEpochForTesting - 1),
                                requestedAtMonotonicNs: clockNs.withLock { $0 },
                                freshnessDeadlineNs: 0
                            )
                            tx.evaluateBoundarySnapshotSyncForTesting(makeSnapshot(timestampUs: wallTsUs + 9_999, pair: goodTxPair), collection: staleTx)
                        case 3:
                            clockNs.withLock { $0 += 5_000_000 }
                            tx.setGate(rng.nextBool())
                        case 4:
                            curPhysCap.muted = rng.nextBool()
                            totalMuteToggles += 1
                        case 5:
                            _ = router.route(to: rng.nextBool() ? rx.playoutAdapter : nil)
                            totalRouteSwitches += 1
                        case 6:
                            activeFmt = (activeFmt.sampleRate == 48_000) ? fmtIn44 : fmtIn48
                            fanOut.handleStreamEvent(.willStop)
                            fanOut.handleStreamEvent(.willStart(StreamTiming(activeFmt, buffer: 0.01, latency: 0), onDevice: true))
                        case 7:
                            if let c2 = fanOut.makeAdapter() {
                                let d2 = FakeADMDelegate(); d2.device = c2
                                _ = c2.initialize(with: d2); _ = c2.initializeRecording(); _ = c2.startRecording()
                                c2.detach()
                            }
                            if let p2 = router.makeAdapter() {
                                let d2 = FakeADMDelegate(); d2.device = p2
                                _ = p2.initialize(with: d2); _ = p2.initializePlayout(); _ = p2.startPlayout()
                                _ = router.route(to: p2)
                                totalRouteSwitches += 1
                                p2.detach()
                            }
                        default:
                            curPhysCap.push(sampleValue: 444, frames: frames, format: activeFmt)
                            let wasOpen = rx.isAudioGateOpen
                            memset(outBuf, 0, outSampleCount * MemoryLayout<Int16>.size)
                            curPhysOut.pull(outBuf, frames: 256, format: fmtOut48)
                            if !wasOpen {
                                assertOutBufAllZero("iter \(i) chaos rx closed")
                                totalClosedProbesChecked += 1
                            }
                        }
                    }

                    curPhysCap.muted = false
                    if activeFmt != fmtIn48 {
                        fanOut.handleStreamEvent(.willStart(StreamTiming(fmtIn48, buffer: 0.01, latency: 0), onDevice: true))
                    }
                    let cg = DispatchGroup()
                    for _ in 0..<2 {
                        cg.enter(); workerA.async { tx.close(); cg.leave() }
                        cg.enter(); workerB.async { rx.close(); cg.leave() }
                    }
                    XCTAssertEqual(cg.wait(timeout: .now() + .seconds(10)), .success)
                }
            }

            // Per-iteration release check (no fixed sleep; generous 15 s limit; distinguishes late vs never).
            let expectedBindings = baselineCounters.installedBindings + 1
            let relRes = linkReleaseTracker.waitUntilReleased(iteration: i, label: "t\(template)", limitSeconds: 15.0) {
                var pending: [String] = []
                if weakSenderA != nil { pending.append("senderA") }
                if weakSenderB != nil { pending.append("senderB") }
                if weakReceiverA != nil { pending.append("receiverA") }
                if weakReceiverB != nil { pending.append("receiverB") }
                if weakCapA != nil { pending.append("capA") }
                if weakCapB != nil { pending.append("capB") }
                if weakPlayA != nil { pending.append("playA") }
                if weakPlayB != nil { pending.append("playB") }
                if weakCapHandleA != nil { pending.append("capHandleA") }
                if weakCapHandleB != nil { pending.append("capHandleB") }
                if weakPlayHandleA != nil { pending.append("playHandleA") }
                if weakPlayHandleB != nil { pending.append("playHandleB") }
                if weakAdmTxA != nil { pending.append("admTxA") }
                if weakAdmRxA != nil { pending.append("admRxA") }
                if fanOut.attachedConsumerCount != 0 { pending.append("capSlots=\(fanOut.attachedConsumerCount)") }
                if router.routedAdapter != nil { pending.append("routedAdapter") }
                let c = PlayoutRouter.resourceCounters()
                if c.activeRoutes != 0 { pending.append("activeRoutes=\(c.activeRoutes)") }
                if c.concurrentDevicePulls != 0 { pending.append("concurrentPulls=\(c.concurrentDevicePulls)") }
                if c.installedBindings != expectedBindings { pending.append("bindings=\(c.installedBindings)") }
                if pending.isEmpty {
                    if !self.probeBothCaptureSlotsFree(fanOut) { pending.append("capSlotProbeNotEmpty") }
                    if !self.probeBothPlayoutSlotsFree(router) { pending.append("playSlotProbeNotEmpty") }
                }
                return pending
            }
                if !relRes.released {
                    XCTFail("NEVER RELEASED iter \(i) (template \(template)) after \(String(format: "%.1f", relRes.waitedMs)) ms: \(relRes.remaining)")
                    iterationFailed = true
                }
            }
            if iterationFailed { return }

            // Rotate CaptureFanOut + PlayoutRouter at iter 0, every 100 iterations, and final iter
            // so worker-callback strong-self cycles, unjoined workers, and Mach semaphore leaks
            // are caught immediately on iter 0 and stress-proven across 201 worker-pair lifecycles!
            if i == 0 || i == totalIterations - 1 || (i + 1) % 100 == 0 {
                if !teardownAndVerifyWorkers(iteration: i) { return }
            }
        }

        // Process-wide resource check at end of test (small documented tolerances):
        // - captureWorkerThreads == baseline, playoutWorkerThreads == baseline (exact)
        // - shutDownWorkerTIDs alive == 0 (exact)
        // - totalThreads <= baseline + 10 (GCD/Swift concurrency worker pool elasticity)
        // - machPorts <= baseline + 32 (system/GCD port caching; 402 workers/semaphores spawned)
        // - openFDs <= baseline + 4 (OS runtime cache)
        // - vmRegions <= baseline + 128 (allows TSan shadow-memory growth while catching +402 unjoined pthread stacks)
        let procRes = waitForProcessResourcesToSettle(
            baseline: baselineResources,
            baselineCounters: baselineCounters,
            baselineRegistryEntries: baselineRegistryEntries,
            shutDownWorkerTIDs: shutDownWorkerTIDs,
            threadTolerance: 10,
            portTolerance: 32,
            fdTolerance: 4,
            vmRegionTolerance: 128,
            limitSeconds: 20.0
        )
        XCTAssertTrue(
            procRes.settled,
            "Process resources leaked after 20,000 cheap iterations (waited \(String(format: "%.1f", procRes.waitedMs)) ms): \(procRes.issues) before=[\(baselineResources.summary)] after=[\(procRes.final.summary)]"
        )

        let elapsedS = Double(cmic_monotonic_now_ns() &- t0) / 1_000_000_000.0
        XCTAssertEqual(countsByTemplate.reduce(0, +), totalIterations)
        print(String(
            format: "CHEAP_STRESS_20000_PROOF iterations=%d workerLifecycles=%d templates=%@ closedProbes=%lld routeSwitches=%lld muteToggles=%lld linkRelease(immediate=%d,late=%d,maxMs=%.3f,detail=%@) workerRelease(immediate=%d,late=%d,maxMs=%.3f,detail=%@) procSettleMs=%.3f before=[%@] after=[%@] elapsed=%.2fs",
            totalIterations,
            workerLifecycleCount,
            String(describing: countsByTemplate),
            totalClosedProbesChecked,
            totalRouteSwitches,
            totalMuteToggles,
            linkReleaseTracker.immediateCount,
            linkReleaseTracker.lateCount,
            linkReleaseTracker.longestLateMs,
            linkReleaseTracker.longestLateDetail,
            workerReleaseTracker.immediateCount,
            workerReleaseTracker.lateCount,
            workerReleaseTracker.longestLateMs,
            workerReleaseTracker.longestLateDetail,
            procRes.waitedMs,
            baselineResources.summary,
            procRes.final.summary,
            elapsedS
        ))
    }

    // MARK: - 200 Real WebRTC Factory Interleaving Iterations with Full Release & Resource Checks

    func test200RealWebRTCFactoryInterleavingsWithReleaseAndResourceChecks() async throws {
        let totalIterations = 200
        let t0 = cmic_monotonic_now_ns()
        var rng = SeededRNG(seed: 0x2026_1230_0200_FEED)

        let tailscaleIP = "100.64.10.1"
        let tailscaleIdx = SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: tailscaleIP)
        let hasTailscale = (tailscaleIdx != nil)
        let boundary = LinkBoundary(
            local: hasTailscale ? tailscaleIP : "127.0.0.1",
            remote: hasTailscale ? tailscaleIP : "127.0.0.1",
            index: tailscaleIdx ?? 1
        )
        let interfaceChecker: any BoundaryInterfaceChecking = hasTailscale
            ? SystemBoundaryInterfaceChecker()
            : StressBoundaryChecker(valid: true)

        func waitAsync(timeoutSeconds: Double = 20.0, pollMs: UInt64 = 10, _ pred: () -> Bool) async -> Bool {
            let dl = cmic_monotonic_now_ns() &+ UInt64(timeoutSeconds * 1_000_000_000.0)
            while cmic_monotonic_now_ns() < dl {
                if pred() { return true }
                try? await Task.sleep(nanoseconds: pollMs * 1_000_000)
            }
            return pred()
        }

        // Warm up WebRTC process-wide initialization (field trials, SSL, GCD/WebRTC thread pools,
        // ProcessRunClock) once BEFORE taking the baseline resource snapshot.
        let preWarmResources = ProcessResourceSnapshot.capture()
        do {
            weak var warmSender: RTCLink?
            weak var warmReceiver: RTCLink?
            weak var warmFanOut: CaptureFanOut?
            weak var warmRouter: PlayoutRouter?
            weak var warmCapW: CaptureWorker?
            weak var warmPlayW: PlayoutWorker?
            var warmTIDs = Set<UInt64>()
            let capStream = SyntheticCaptureStream()
            let output = CountingLoopbackOutput()
            try await {
                let fanOut = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: false)
                let router = PlayoutRouter(output: output)
                warmFanOut = fanOut; warmRouter = router
                warmCapW = fanOut.worker; warmPlayW = router.worker
                #if DEBUG
                if fanOut.workerThreadIDForTesting != 0 { warmTIDs.insert(fanOut.workerThreadIDForTesting) }
                if router.workerThreadIDForTesting != 0 { warmTIDs.insert(router.workerThreadIDForTesting) }
                #endif
                capStream.startSyntheticToneThread()
                output.startOutput(token: 1)
                let cfg = RTCLinkConfiguration(statsPollIntervalMs: 50, interfaceChecker: interfaceChecker)
                let s = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
                let r = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: cfg)
                warmSender = s; warmReceiver = r
                if hasTailscale, case .success(let off) = await s.prepareOffer() {
                    _ = await r.acceptOfferAndPrepareAnswer(off.sdpData)
                }
                s.close(); r.close()
                capStream.stopSyntheticToneThread()
                output.stopOutput(token: 1)
            }()
            var warmTracker = ReleaseWaitTracker()
            let wr = await warmTracker.waitUntilReleasedAsync(iteration: -1, label: "webrtc-warmup", limitSeconds: 30.0) {
                var p: [String] = []
                if warmSender != nil { p.append("sender") }
                if warmReceiver != nil { p.append("receiver") }
                if warmFanOut != nil { p.append("fanOut") }
                if warmRouter != nil { p.append("router") }
                if warmCapW != nil { p.append("capWorker") }
                if warmPlayW != nil { p.append("playWorker") }
                let snap = ProcessResourceSnapshot.capture()
                if snap.captureWorkerThreads > preWarmResources.captureWorkerThreads
                    || snap.playoutWorkerThreads > preWarmResources.playoutWorkerThreads {
                    p.append("workersAlive(cap=\(snap.captureWorkerThreads)/\(preWarmResources.captureWorkerThreads),play=\(snap.playoutWorkerThreads)/\(preWarmResources.playoutWorkerThreads))")
                }
                if !warmTIDs.isDisjoint(with: snap.threadIDs) { p.append("warmTIDAlive") }
                return p
            }
            XCTAssertTrue(wr.released, "Real WebRTC warmup never released: \(wr.remaining)")
        }

        let baselineResources = ProcessResourceSnapshot.capture()
        let baselineCounters = PlayoutRouter.resourceCounters()
        #if DEBUG
        let baselineRegistryEntries: Int? = PhysicalBindingRegistry.shared.entryCountForTesting
        #else
        let baselineRegistryEntries: Int? = nil
        #endif

        var countsByScenario = [Int](repeating: 0, count: 4)
        var linkReleaseTracker = ReleaseWaitTracker()
        var workerReleaseTracker = ReleaseWaitTracker()
        var shutDownWorkerTIDs = Set<UInt64>()
        var workerLifecycleCount = 0
        var totalFactoriesCreated = 0
        var totalFullConnectsVerified = 0
        var totalMuteToggles = 0
        var totalRouteSwitches = 0

        var capStream = SyntheticCaptureStream()
        var output = CountingLoopbackOutput()
        var fanOutOpt: CaptureFanOut?
        var routerOpt: PlayoutRouter?
        weak var weakCurFanOut: CaptureFanOut?
        weak var weakCurRouter: PlayoutRouter?
        weak var weakCurCapWorker: CaptureWorker?
        weak var weakCurPlayWorker: PlayoutWorker?
        var curWorkerTIDs = Set<UInt64>()

        func ensureRealWorkers() -> (CaptureFanOut, PlayoutRouter) {
            if let f = fanOutOpt, let r = routerOpt { return (f, r) }
            capStream = SyntheticCaptureStream()
            capStream.setFrameSizeSequence([128, 256, 480, 512])
            output = CountingLoopbackOutput()
            output.setFrameSizeSequence([256, 480])
            let f = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: false)
            let r = PlayoutRouter(output: output)
            capStream.startSyntheticToneThread()
            output.startOutput(token: 1)
            fanOutOpt = f; routerOpt = r
            weakCurFanOut = f; weakCurRouter = r
            weakCurCapWorker = f.worker; weakCurPlayWorker = r.worker
            curWorkerTIDs.removeAll(keepingCapacity: true)
            #if DEBUG
            if f.workerThreadIDForTesting != 0 {
                curWorkerTIDs.insert(f.workerThreadIDForTesting)
                shutDownWorkerTIDs.insert(f.workerThreadIDForTesting)
            }
            if r.workerThreadIDForTesting != 0 {
                curWorkerTIDs.insert(r.workerThreadIDForTesting)
                shutDownWorkerTIDs.insert(r.workerThreadIDForTesting)
            }
            #endif
            return (f, r)
        }

        @discardableResult
        func teardownRealWorkers(iteration: Int) async -> Bool {
            guard fanOutOpt != nil || routerOpt != nil else { return true }
            capStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
            fanOutOpt = nil
            routerOpt = nil
            workerLifecycleCount += 1
            let tidsToCheck = curWorkerTIDs
            let res = await workerReleaseTracker.waitUntilReleasedAsync(
                iteration: iteration,
                label: "real-worker-lifecycle",
                limitSeconds: 30.0
            ) {
                var pending: [String] = []
                if weakCurFanOut != nil { pending.append("fanOut") }
                if weakCurRouter != nil { pending.append("router") }
                if weakCurCapWorker != nil { pending.append("capWorker") }
                if weakCurPlayWorker != nil { pending.append("playWorker") }
                let c = PlayoutRouter.resourceCounters()
                if c.installedBindings != baselineCounters.installedBindings {
                    pending.append("installedBindings=\(c.installedBindings)")
                }
                if c.activeRoutes != 0 { pending.append("activeRoutes=\(c.activeRoutes)") }
                if c.concurrentDevicePulls != 0 { pending.append("concurrentPulls=\(c.concurrentDevicePulls)") }
                #if DEBUG
                if let baseReg = baselineRegistryEntries {
                    let curReg = PhysicalBindingRegistry.shared.entryCountForTesting
                    if curReg != baseReg { pending.append("bindingRegistry=\(curReg)") }
                }
                #endif
                if pending.isEmpty {
                    let snap = ProcessResourceSnapshot.capture()
                    if snap.captureWorkerThreads != baselineResources.captureWorkerThreads {
                        pending.append("capWorkerThreads=\(snap.captureWorkerThreads)!=baseline(\(baselineResources.captureWorkerThreads))")
                    }
                    if snap.playoutWorkerThreads != baselineResources.playoutWorkerThreads {
                        pending.append("playWorkerThreads=\(snap.playoutWorkerThreads)!=baseline(\(baselineResources.playoutWorkerThreads))")
                    }
                    if !tidsToCheck.isEmpty && !tidsToCheck.isDisjoint(with: snap.threadIDs) {
                        pending.append("shutDownWorkerTIDStillAlive")
                    }
                }
                return pending
            }
            curWorkerTIDs.removeAll(keepingCapacity: true)
            if !res.released {
                XCTFail("NEVER RELEASED real workers at iter \(iteration) after \(String(format: "%.1f", res.waitedMs)) ms: \(res.remaining)")
                return false
            }
            return true
        }

        defer {
            capStream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
            fanOutOpt = nil
            routerOpt = nil
        }

        func connectProxiedPair(
            sender: RTCLink,
            receiver: RTCLink,
            forwarder: TailscaleUDPForwarder
        ) async -> Bool {
            guard case .success(let off) = await sender.prepareOffer(),
                  let senderPort = off.validated.bundleCandidatePorts.first,
                  let senderPwd = extractIcePwd(from: off.validated.sdp) else {
                return false
            }
            forwarder.setEndpoints(senderPort: senderPort, receiverPort: 0, senderIcePwd: senderPwd)
            let proxiedOffer = rewriteCandidatePortInSDP(off.validated.sdp, from: senderPort, to: forwarder.portSeenByReceiver)
            guard case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(Data(proxiedOffer.utf8)),
                  let receiverPort = ans.validated.bundleCandidatePorts.first,
                  let receiverPwd = extractIcePwd(from: ans.validated.sdp) else {
                return false
            }
            forwarder.setEndpoints(
                senderPort: senderPort,
                receiverPort: receiverPort,
                senderIcePwd: senderPwd,
                receiverIcePwd: receiverPwd,
                expectedAudioPayloadType: UInt8(off.validated.opusPayloadType)
            )
            let proxiedAnswer = rewriteCandidatePortInSDP(ans.validated.sdp, from: receiverPort, to: forwarder.portSeenBySender)
            guard case .success = await sender.applyAnswer(Data(proxiedAnswer.utf8)) else {
                return false
            }
            return await waitAsync(timeoutSeconds: 20.0, pollMs: 10) {
                (sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isControlChannelOpen)
                    || sender.isClosed
                    || receiver.isClosed
            } && sender.isBoundaryVerified && receiver.isBoundaryVerified
        }

        for i in 0..<totalIterations {
            var iterationFailed = false
            try await {
                let (fanOut, router) = ensureRealWorkers()
                let scenario = rng.nextInt(upperBound: 4)
                countsByScenario[scenario] += 1

            weak var weakSenderA: RTCLink?
            weak var weakSenderB: RTCLink?
            weak var weakReceiverA: RTCLink?
            weak var weakReceiverB: RTCLink?
            weak var weakCapA: CaptureDeviceAdapter?
            weak var weakCapB: CaptureDeviceAdapter?
            weak var weakPlayA: PlayoutDeviceAdapter?
            weak var weakPlayB: PlayoutDeviceAdapter?
            weak var weakCapHandleA: RouteConsumerHandle?
            weak var weakCapHandleB: RouteConsumerHandle?
            weak var weakPlayHandleA: RouteConsumerHandle?
            weak var weakPlayHandleB: RouteConsumerHandle?

            try await {
                let requireExplicitGate = rng.nextBool()
                var cfg = RTCLinkConfiguration(
                    requireExplicitGate: requireExplicitGate,
                    statsPollIntervalMs: 50,
                    interfaceChecker: interfaceChecker
                )
                cfg.gatherTimeoutSeconds = 15.0
                var rxCfg = RTCLinkConfiguration(
                    requireExplicitGate: false,
                    statsPollIntervalMs: 50,
                    interfaceChecker: interfaceChecker
                )
                rxCfg.gatherTimeoutSeconds = 15.0

                switch scenario {
                case 0:
                    // Scenario 0: Full live WebRTC connect (proxied on Tailscale) + mute + route + suspend + revoke + concurrent close.
                    let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
                    let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: rxCfg)
                    totalFactoriesCreated += 2
                    weakSenderA = sender; weakReceiverA = receiver
                    weakCapA = sender.captureAdapter; weakPlayA = receiver.playoutAdapter
                    weakCapHandleA = sender.captureAdapter?.handle; weakPlayHandleA = receiver.playoutAdapter?.handle

                    var forwarder: TailscaleUDPForwarder?
                    defer {
                        sender.close(); receiver.close(); forwarder?.stop()
                        capStream.muted = false
                    }

                    if requireExplicitGate { sender.setGate(true) }
                    if hasTailscale {
                        let fwd = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
                        forwarder = fwd
                        if await connectProxiedPair(sender: sender, receiver: receiver, forwarder: fwd) {
                            totalFullConnectsVerified += 1
                            XCTAssertEqual(router.route(to: receiver.playoutAdapter), .switched)
                            totalRouteSwitches += 1

                            // Mute + control message + unmute
                            capStream.muted = true; totalMuteToggles += 1
                            _ = sender.sendControl(.state(seq: 1, ack: 0, capture: "running", muted: true, muteRev: 1))
                            capStream.muted = false; totalMuteToggles += 1
                            _ = sender.sendControl(.state(seq: 2, ack: 0, capture: "running", muted: false, muteRev: 2))

                            // Suspend / revoke
                            if rng.nextBool() {
                                sender.recheckBoundary()
                                receiver.recheckBoundary()
                            } else {
                                sender.setGate(false)
                                _ = router.route(to: nil)
                                totalRouteSwitches += 1
                            }

                            let stA = Task { await sender.fetchStatistics() }
                            let stB = Task { await receiver.fetchStatistics() }
                            async let cTx: Void = Task.detached { sender.close() }.value
                            async let cRx: Void = Task.detached { receiver.close() }.value
                            _ = await (cTx, cRx)
                            _ = await stA.value
                            _ = await stB.value
                        }
                    } else {
                        capStream.muted = rng.nextBool(); totalMuteToggles += 1
                        sender.recheckBoundary(); receiver.recheckBoundary()
                        sender.setGate(false)
                    }

                case 1:
                    // Scenario 1: Stage TWO concurrent real WebRTC link pairs (4 factories, saturating both slots),
                    // route switch A -> B -> nil, mute across switch, revoke/close A while B stays alive, close B!
                    let senderA = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
                    let receiverA = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: rxCfg)
                    let senderB = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
                    let receiverB = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: rxCfg)
                    totalFactoriesCreated += 4
                    weakSenderA = senderA; weakReceiverA = receiverA
                    weakSenderB = senderB; weakReceiverB = receiverB
                    weakCapA = senderA.captureAdapter; weakPlayA = receiverA.playoutAdapter
                    weakCapB = senderB.captureAdapter; weakPlayB = receiverB.playoutAdapter
                    weakCapHandleA = senderA.captureAdapter?.handle; weakPlayHandleA = receiverA.playoutAdapter?.handle
                    weakCapHandleB = senderB.captureAdapter?.handle; weakPlayHandleB = receiverB.playoutAdapter?.handle

                    var fwdA: TailscaleUDPForwarder?
                    var fwdB: TailscaleUDPForwarder?
                    defer {
                        senderA.close(); receiverA.close(); senderB.close(); receiverB.close()
                        fwdA?.stop(); fwdB?.stop()
                        capStream.muted = false
                    }

                    XCTAssertEqual(fanOut.attachedConsumerCount, 2)
                    if requireExplicitGate { senderA.setGate(true); senderB.setGate(true) }

                    if hasTailscale {
                        let fa = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
                        fwdA = fa
                        if await connectProxiedPair(sender: senderA, receiver: receiverA, forwarder: fa) {
                            totalFullConnectsVerified += 1
                            _ = router.route(to: receiverA.playoutAdapter)
                            totalRouteSwitches += 1
                        }
                        if rng.nextBool() {
                            // Full second connect + warm route switch A -> B!
                            let fb = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
                            fwdB = fb
                            if await connectProxiedPair(sender: senderB, receiver: receiverB, forwarder: fb) {
                                totalFullConnectsVerified += 1
                                capStream.muted = true; totalMuteToggles += 1
                                _ = router.route(to: receiverB.playoutAdapter)
                                totalRouteSwitches += 1
                                capStream.muted = false; totalMuteToggles += 1
                            }
                        } else {
                            // Stage B through Offer/Answer only, then revoke A and close both!
                            if case .success(let offB) = await senderB.prepareOffer() {
                                _ = await receiverB.acceptOfferAndPrepareAnswer(offB.sdpData)
                            }
                        }
                    }

                    if rng.nextBool() {
                        senderA.invalidateBoundary(); receiverA.invalidateBoundary()
                    } else {
                        senderA.setGate(false); receiverA.recheckBoundary()
                        senderA.close(); receiverA.close()
                    }
                    _ = router.route(to: nil)
                    totalRouteSwitches += 1
                    senderB.close(); receiverB.close()

                case 2:
                    // Scenario 2: Mid-gather OR mid-apply cancellation + suspend/revoke + concurrent close.
                    let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
                    let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: rxCfg)
                    totalFactoriesCreated += 2
                    weakSenderA = sender; weakReceiverA = receiver
                    weakCapA = sender.captureAdapter; weakPlayA = receiver.playoutAdapter
                    weakCapHandleA = sender.captureAdapter?.handle; weakPlayHandleA = receiver.playoutAdapter?.handle
                    defer { sender.close(); receiver.close() }

                    if hasTailscale && rng.nextBool() {
                        // Cancel mid-gather
                        sender.testingHookOnPhaseEntered = { [weak sender] phase in
                            if phase == .gatheringLocalOffer { sender?.close(reason: .cancelled) }
                        }
                        _ = await sender.prepareOffer()
                        sender.testingHookOnPhaseEntered = nil
                        receiver.close()
                    } else if hasTailscale,
                              case .success(let off) = await sender.prepareOffer(),
                              case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(off.sdpData) {
                        // Cancel mid-apply with held native setRemoteDescription completion
                        let heldBox = OSAllocatedUnfairLock<(@Sendable ((any Error)?) -> Void)?>(initialState: nil)
                        let entered = RTAtomicInt32(0)
                        sender.testingSetRemoteDescriptionOperation = { _, _, completion in
                            heldBox.withLock { $0 = completion }
                            entered.store(1)
                        }
                        let applyTask = Task { await sender.applyAnswer(ans.sdpData) }
                        _ = await waitAsync(timeoutSeconds: 15.0, pollMs: 1) { entered.load() == 1 }
                        sender.recheckBoundary()
                        sender.close(reason: .cancelled)
                        _ = await applyTask.value
                        let late = heldBox.withLock { c -> (@Sendable ((any Error)?) -> Void)? in let r = c; c = nil; return r }
                        late?(nil)
                        await sender.flushWorkQueueForTesting()
                        sender.testingSetRemoteDescriptionOperation = nil
                        receiver.close()
                    } else {
                        sender.recheckBoundary(); receiver.recheckBoundary()
                        sender.invalidateBoundary(); receiver.invalidateBoundary()
                    }

                default:
                    // Scenario 3: Rapid create/stage + mute + stream/output stop-start + revoke + reentrant close.
                    let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
                    let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: rxCfg)
                    totalFactoriesCreated += 2
                    weakSenderA = sender; weakReceiverA = receiver
                    weakCapA = sender.captureAdapter; weakPlayA = receiver.playoutAdapter
                    weakCapHandleA = sender.captureAdapter?.handle; weakPlayHandleA = receiver.playoutAdapter?.handle
                    defer { sender.close(); receiver.close(); capStream.muted = false }

                    sender.onEvent = { [weak sender] ev in if case .closed = ev { sender?.close() } }
                    receiver.onEvent = { [weak receiver] ev in if case .closed = ev { receiver?.close() } }

                    capStream.muted = rng.nextBool(); totalMuteToggles += 1
                    sender.setGate(rng.nextBool())
                    if hasTailscale && rng.nextBool() {
                        _ = await sender.prepareOffer()
                    }
                    if rng.nextBool() {
                        sender.recheckBoundary(); receiver.recheckBoundary()
                    }
                    if rng.nextBool() {
                        sender.invalidateBoundary(); receiver.invalidateBoundary()
                    } else {
                        async let c1: Void = Task.detached { sender.close() }.value
                        async let c2: Void = Task.detached { receiver.close() }.value
                        _ = await (c1, c2)
                    }
                }
            }()

            // Per-iteration release check (no fixed sleep; generous 30 s limit; distinguishes late vs never).
            let expectedBindings = baselineCounters.installedBindings + 1
            let relRes = await linkReleaseTracker.waitUntilReleasedAsync(
                iteration: i,
                label: "real-s\(scenario)",
                limitSeconds: 30.0
            ) {
                var pending: [String] = []
                if weakSenderA != nil { pending.append("senderA") }
                if weakSenderB != nil { pending.append("senderB") }
                if weakReceiverA != nil { pending.append("receiverA") }
                if weakReceiverB != nil { pending.append("receiverB") }
                if weakCapA != nil { pending.append("capA") }
                if weakCapB != nil { pending.append("capB") }
                if weakPlayA != nil { pending.append("playA") }
                if weakPlayB != nil { pending.append("playB") }
                if weakCapHandleA != nil { pending.append("capHandleA") }
                if weakCapHandleB != nil { pending.append("capHandleB") }
                if weakPlayHandleA != nil { pending.append("playHandleA") }
                if weakPlayHandleB != nil { pending.append("playHandleB") }
                if fanOut.attachedConsumerCount != 0 { pending.append("capSlots=\(fanOut.attachedConsumerCount)") }
                if router.routedAdapter != nil { pending.append("routedAdapter") }
                let c = PlayoutRouter.resourceCounters()
                if c.activeRoutes != 0 { pending.append("activeRoutes=\(c.activeRoutes)") }
                if c.concurrentDevicePulls != 0 { pending.append("concurrentPulls=\(c.concurrentDevicePulls)") }
                if c.installedBindings != expectedBindings { pending.append("bindings=\(c.installedBindings)") }
                if pending.isEmpty {
                    if !self.probeBothCaptureSlotsFree(fanOut) { pending.append("capSlotProbeNotEmpty") }
                    if !self.probeBothPlayoutSlotsFree(router) { pending.append("playSlotProbeNotEmpty") }
                }
                return pending
            }
                if !relRes.released {
                    XCTFail("NEVER RELEASED real WebRTC iter \(i) (scenario \(scenario)) after \(String(format: "%.1f", relRes.waitedMs)) ms: \(relRes.remaining)")
                    iterationFailed = true
                }
            }()
            if iterationFailed { return }

            // Rotate CaptureFanOut + PlayoutRouter at iter 0, every 20 iterations, and final iter
            // (12 full worker-pair lifecycles across 200 real-factory iterations).
            if i == 0 || i == totalIterations - 1 || (i + 1) % 20 == 0 {
                if await !teardownRealWorkers(iteration: i) { return }
            }
        }

        // Process-wide resource check at end of test (small documented tolerances):
        // - captureWorkerThreads == 0, playoutWorkerThreads == 0 (exact)
        // - shutDownWorkerTIDs alive == 0 (exact)
        // - totalThreads <= baseline + 10 (WebRTC/GCD/Swift concurrency thread pool elasticity across 400+ factories)
        // - machPorts <= baseline + 64 (system/GCD/WebRTC port caching across 400+ factories)
        // - openFDs <= baseline + 6 (OS runtime cache across hundreds of UDP sockets)
        // - vmRegions <= baseline + 128 (malloc magazine growth across 500+ factories while catching unjoined stacks)
        let procRes = waitForProcessResourcesToSettle(
            baseline: baselineResources,
            baselineCounters: baselineCounters,
            baselineRegistryEntries: baselineRegistryEntries,
            shutDownWorkerTIDs: shutDownWorkerTIDs,
            threadTolerance: 10,
            portTolerance: 64,
            fdTolerance: 6,
            vmRegionTolerance: 128,
            limitSeconds: 30.0
        )
        XCTAssertTrue(
            procRes.settled,
            "Process resources leaked after 200 real WebRTC iterations (waited \(String(format: "%.1f", procRes.waitedMs)) ms): \(procRes.issues) before=[\(baselineResources.summary)] after=[\(procRes.final.summary)]"
        )

        let elapsedS = Double(cmic_monotonic_now_ns() &- t0) / 1_000_000_000.0
        XCTAssertEqual(countsByScenario.reduce(0, +), totalIterations)
        print(String(
            format: "REAL_WEBRTC_200_PROOF iterations=%d hasTailscale=%@ factories=%d verifiedConnects=%d workerLifecycles=%d scenarios=%@ routeSwitches=%d muteToggles=%d linkRelease(immediate=%d,late=%d,maxMs=%.3f,detail=%@) workerRelease(immediate=%d,late=%d,maxMs=%.3f,detail=%@) procSettleMs=%.3f before=[%@] after=[%@] elapsed=%.2fs",
            totalIterations,
            hasTailscale ? "true" : "false",
            totalFactoriesCreated,
            totalFullConnectsVerified,
            workerLifecycleCount,
            String(describing: countsByScenario),
            totalRouteSwitches,
            totalMuteToggles,
            linkReleaseTracker.immediateCount,
            linkReleaseTracker.lateCount,
            linkReleaseTracker.longestLateMs,
            linkReleaseTracker.longestLateDetail,
            workerReleaseTracker.immediateCount,
            workerReleaseTracker.lateCount,
            workerReleaseTracker.longestLateMs,
            workerReleaseTracker.longestLateDetail,
            procRes.waitedMs,
            baselineResources.summary,
            procRes.final.summary,
            elapsedS
        ))
    }
}
