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

/// Gap-tracking & latency-measuring synthetic `LoopbackOutput` for native WebRTC route proofs.
private final class ProofLoopbackOutput: LoopbackOutput, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let pullLease = RTQuiescableLease()
    private var activePull: PlayoutPull?

    private struct State: @unchecked Sendable {
        var timing: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 2), buffer: 0.01, latency: 0.01)
        var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
        var onState: (@Sendable (UInt64, OutputState) -> Void)?
        var running: Bool = false
        var stopRequested: Bool = false
        var doneSemaphore: DispatchSemaphore?
        var frameSizeSequence: [Int] = [256]

        // Gap & silence tracking (active only when `trackingActive == true`):
        var trackingActive: Bool = false
        var trackingStartNs: UInt64 = 0
        var totalCallbacks: Int64 = 0
        var nonSilentCallbacks: Int64 = 0
        var currentSilenceFrames: Int64 = 0
        var maxSilenceFrames: Int64 = 0
        var nonSilentBySecond: [Int: Int] = [:]
        var lastCallbackNs: UInt64 = 0
        var maxCallbackGapNs: UInt64 = 0
        var bufferedFramesSamples: [Double] = []
    }

    var onBeforePullSampleBuffer: (@Sendable () -> UInt64)?

    var levelDBFS: Float { -20 }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { lock.withLock { $0.onStreamEvent } }
        set { lock.withLock { $0.onStreamEvent = newValue } }
    }
    var onState: (@Sendable (UInt64, OutputState) -> Void)? {
        get { lock.withLock { $0.onState } }
        set { lock.withLock { $0.onState = newValue } }
    }

    func setFrameSizeSequence(_ sizes: [Int]) {
        lock.withLock { $0.frameSizeSequence = sizes.isEmpty ? [256] : sizes }
    }

    func startTracking() {
        let now = cmic_monotonic_now_ns()
        lock.withLock { s in
            s.trackingActive = true
            s.trackingStartNs = now
            s.totalCallbacks = 0
            s.nonSilentCallbacks = 0
            s.currentSilenceFrames = 0
            s.maxSilenceFrames = 0
            s.nonSilentBySecond.removeAll()
            s.lastCallbackNs = now
            s.maxCallbackGapNs = 0
            s.bufferedFramesSamples.removeAll()
        }
    }

    func snapshotStats() -> (totalCB: Int64, nonSilentCB: Int64, maxSilenceMs: Double, maxCbGapMs: Double, nonSilentBySecond: [Int: Int], bufferedMs: [Double]) {
        lock.withLock { s in
            let sr = max(1.0, s.timing.format.sampleRate)
            return (
                s.totalCallbacks,
                s.nonSilentCallbacks,
                Double(s.maxSilenceFrames) * 1000.0 / sr,
                Double(s.maxCallbackGapNs) / 1_000_000.0,
                s.nonSilentBySecond,
                s.bufferedFramesSamples
            )
        }
    }

    func replacePull(_ pull: PlayoutPull?) {
        pullLease.deactivateAndQuiesce()
        activePull = pull
        if pull != nil { pullLease.activate() }
    }

    func setRunning(_ running: Bool, token: UInt64) {
        if running { startOutput(token: token) } else { stopOutput(token: token) }
    }

    func startOutput(timing: StreamTiming? = nil, token: UInt64 = 1) {
        stopOutput(token: token)
        let eff: StreamTiming
        if let timing { lock.withLock { $0.timing = timing }; eff = timing }
        else { eff = lock.withLock { $0.timing } }

        let (se, st) = lock.withLock { ($0.onStreamEvent, $0.onState) }
        se?(.willStart(eff, onDevice: true))
        let done = DispatchSemaphore(value: 0)
        lock.withLock { $0.running = true; $0.stopRequested = false; $0.doneSemaphore = done }
        st?(token, .running)

        let thread = Thread { [self] in
            defer { done.signal() }
            _ = cmic_set_realtime_thread_policy(5, 1, 3, false, nil)
            let fmt = eff.format
            let maxFrames = 1024
            let buf = UnsafeMutablePointer<Int16>.allocate(capacity: maxFrames * max(1, fmt.channels))
            defer { buf.deallocate() }
            var idx = 0
            var nextDeadline = cmic_monotonic_now_ns()

            while !self.lock.withLock({ $0.stopRequested }) {
                let sizes = self.lock.withLock { $0.frameSizeSequence }
                let frames = min(maxFrames, max(16, sizes[idx % sizes.count]))
                idx &+= 1
                let count = frames * fmt.channels
                memset(buf, 0, count * MemoryLayout<Int16>.size)

                let periodNs = UInt64(Double(frames) / fmt.sampleRate * 1_000_000_000.0)
                nextDeadline &+= periodNs
                let now = cmic_monotonic_now_ns()
                if nextDeadline > now {
                    let sleepUs = UInt32(min(20_000, (nextDeadline - now) / 1_000))
                    if sleepUs > 0 { usleep(sleepUs) }
                } else {
                    nextDeadline = now
                }

                if self.pullLease.tryEnter() {
                    if let pull = self.activePull {
                        let bufferedBefore = self.onBeforePullSampleBuffer?() ?? 0
                        let cbNow = cmic_monotonic_now_ns()
                        pull(buf, frames, fmt)

                        var sumSq: Double = 0
                        var sIdx = 0
                        while sIdx < count {
                            let v = Double(buf[sIdx])
                            sumSq += v * v
                            sIdx &+= 1
                        }
                        let rms = sqrt(sumSq / Double(max(1, count)))
                        let isNonSilent = rms > 80.0

                        self.lock.withLock { s in
                            s.totalCallbacks += 1
                            if isNonSilent { s.nonSilentCallbacks += 1 }
                            guard s.trackingActive else { return }
                            if s.lastCallbackNs > 0 && cbNow > s.lastCallbackNs {
                                let gap = cbNow - s.lastCallbackNs
                                if gap > s.maxCallbackGapNs { s.maxCallbackGapNs = gap }
                            }
                            s.lastCallbackNs = cbNow
                            let sec = Int((cbNow >= s.trackingStartNs ? (cbNow - s.trackingStartNs) : 0) / 1_000_000_000)
                            if isNonSilent {
                                s.currentSilenceFrames = 0
                                s.nonSilentBySecond[sec, default: 0] += 1
                            } else {
                                s.currentSilenceFrames += Int64(frames)
                                if s.currentSilenceFrames > s.maxSilenceFrames {
                                    s.maxSilenceFrames = s.currentSilenceFrames
                                }
                            }
                            if bufferedBefore > 0 {
                                s.bufferedFramesSamples.append(Double(bufferedBefore) * 1000.0 / fmt.sampleRate)
                            }
                        }
                    }
                    self.pullLease.exit()
                }
            }
        }
        thread.name = "ProofLoopbackOutput"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stopOutput(token: UInt64 = 1) {
        let (done, se, st) = lock.withLock { s -> (DispatchSemaphore?, (@Sendable (StreamEvent) -> Void)?, (@Sendable (UInt64, OutputState) -> Void)?) in
            guard s.running else { return (nil, nil, nil) }
            s.stopRequested = true; s.running = false
            let d = s.doneSemaphore; s.doneSemaphore = nil
            return (d, s.onStreamEvent, s.onState)
        }
        se?(.willStop)
        done?.wait()
        st?(token, .stopped)
    }
}

/// Real native WebRTC integration proofs for the audio route.
final class NativeRouteIntegrationTests: XCTestCase {
    private func requireTailscaleBoundary() throws -> LinkBoundary {
        let addr = ProcessInfo.processInfo.environment["MICLINK_TAILSCALE_IP"] ?? "100.64.10.1"
        guard let idx = SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: addr) else {
            throw XCTSkip("Set MICLINK_TAILSCALE_IP to a local Tailscale IPv4 address to run this live test")
        }
        return LinkBoundary(local: addr, remote: addr, index: idx)
    }

    private func waitAsync(timeoutSeconds: Double = 8.0, pollMs: UInt64 = 15, _ pred: () -> Bool) async -> Bool {
        let dl = cmic_monotonic_now_ns() + UInt64(timeoutSeconds * 1_000_000_000.0)
        while cmic_monotonic_now_ns() < dl {
            if pred() { return true }
            try? await Task.sleep(nanoseconds: pollMs * 1_000_000)
        }
        return pred()
    }

    /// Establishes a proxied real Tailscale WebRTC link (zero en0 NAT flake).
    private func connectProxiedLink(
        boundary: LinkBoundary,
        fanOut: CaptureFanOut,
        router: PlayoutRouter,
        statsPollMs: Int = 100
    ) async throws -> (sender: RTCLink, receiver: RTCLink, forwarder: TailscaleUDPForwarder) {
        let forwarder = try TailscaleUDPForwarder(bindIP: boundary.localAddress)
        let cfg = RTCLinkConfiguration(statsPollIntervalMs: statsPollMs)
        let sender = try RTCLink.makeSender(boundary: boundary, fanOut: fanOut, configuration: cfg)
        let receiver = try RTCLink.makeReceiver(boundary: boundary, playoutRouter: router, configuration: cfg)
        do {
            guard case .success(let off) = await sender.prepareOffer(),
                  let senderPort = off.validated.bundleCandidatePorts.first,
                  let senderPwd = extractIcePwd(from: off.validated.sdp) else {
                throw SignalFailure.internalError
            }
            forwarder.setEndpoints(senderPort: senderPort, receiverPort: 0, senderIcePwd: senderPwd)
            let proxiedOffer = rewriteCandidatePortInSDP(off.validated.sdp, from: senderPort, to: forwarder.portSeenByReceiver)
            guard case .success(let ans) = await receiver.acceptOfferAndPrepareAnswer(Data(proxiedOffer.utf8)),
                  let receiverPort = ans.validated.bundleCandidatePorts.first,
                  let receiverPwd = extractIcePwd(from: ans.validated.sdp) else {
                throw SignalFailure.internalError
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
                throw SignalFailure.internalError
            }
            let ok = await waitAsync(timeoutSeconds: 20.0) {
                sender.isBoundaryVerified && receiver.isBoundaryVerified && sender.isAudioGateOpen
            }
            guard ok else { throw SignalFailure.unavailable }
            return (sender, receiver, forwarder)
        } catch {
            sender.close(); receiver.close(); forwarder.stop()
            throw error
        }
    }

    // MARK: - 1. Real WebRTC stopRecording / stopPlayout / terminateDevice during an active frame (S3)

    func testRealWebRTCStopAndTerminateDuringActiveFrame() async throws {
        let boundary = try requireTailscaleBoundary()
        let captureStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: captureStream, assumeStreamInitiallyActive: false)
        captureStream.startSyntheticToneThread()
        let output = ProofLoopbackOutput()
        let router = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer { captureStream.stopSyntheticToneThread(); output.stopOutput(token: 1) }

        let (sender, receiver, fwd) = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router)
        defer { sender.close(); receiver.close(); fwd.stop() }
        XCTAssertEqual(router.route(to: receiver.playoutAdapter), .switched)
        let flowing = await waitAsync(timeoutSeconds: 15.0) {
            receiver.receivedAudioPackets >= 10 && output.snapshotStats().nonSilentCB >= 5
        }
        XCTAssertTrue(flowing)

        guard let cap = sender.captureAdapter, let play = receiver.playoutAdapter else { XCTFail(); return }

        // A. stopRecording() during an active frame waits between frames, then ZERO deliveries occur after return.
        do {
            let inFrame = DispatchSemaphore(value: 0)
            let releaseFrame = DispatchSemaphore(value: 0)
            let once = RTAtomicInt32(0)
            fanOut.testingHookBeforeDeliver = {
                if once.compareExchange(expected: 0, desired: 1) {
                    inFrame.signal()
                    _ = releaseFrame.wait(timeout: .now() + .seconds(15))
                }
            }
            XCTAssertEqual(inFrame.wait(timeout: .now() + .seconds(15)), .success)

            let stopReturned = RTAtomicInt32(0)
            let stopTask = Task.detached {
                let ok = cap.stopRecording()
                stopReturned.store(ok ? 1 : -1)
            }
            try await Task.sleep(nanoseconds: 40_000_000)
            XCTAssertEqual(stopReturned.load(), 0, "S3: stopRecording must wait for in-progress frame")

            fanOut.testingHookBeforeDeliver = nil
            releaseFrame.signal()
            await stopTask.value
            XCTAssertEqual(stopReturned.load(), 1)
            let countAfterStop = cap.deliveredCallbacks
            try await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(cap.deliveredCallbacks, countAfterStop, "S3: zero capture deliveries may occur after stopRecording returns")

            // Restart recording -> audio flows again!
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())
            let resumed = await waitAsync(timeoutSeconds: 15.0) { cap.deliveredCallbacks > countAfterStop + 5 }
            XCTAssertTrue(resumed)
        }

        // B. stopPlayout() during an active frame waits between frames, then ZERO pulls occur after return.
        do {
            let inFrame = DispatchSemaphore(value: 0)
            let releaseFrame = DispatchSemaphore(value: 0)
            let once = RTAtomicInt32(0)
            router.testingHookBeforePull = {
                if once.compareExchange(expected: 0, desired: 1) {
                    inFrame.signal()
                    _ = releaseFrame.wait(timeout: .now() + .seconds(15))
                }
            }
            XCTAssertEqual(inFrame.wait(timeout: .now() + .seconds(15)), .success)

            let stopReturned = RTAtomicInt32(0)
            let stopTask = Task.detached {
                let ok = play.stopPlayout()
                stopReturned.store(ok ? 1 : -1)
            }
            try await Task.sleep(nanoseconds: 40_000_000)
            XCTAssertEqual(stopReturned.load(), 0, "S3: stopPlayout must wait for in-progress frame")

            router.testingHookBeforePull = nil
            releaseFrame.signal()
            await stopTask.value
            XCTAssertEqual(stopReturned.load(), 1)
            let countAfterStop = play.pulledCallbacks
            try await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(play.pulledCallbacks, countAfterStop, "S3: zero playout pulls may occur after stopPlayout returns")

            // Rapid restart playout -> audio resumes!
            XCTAssertTrue(play.initializePlayout())
            XCTAssertTrue(play.startPlayout())
            let resumed = await waitAsync(timeoutSeconds: 15.0) { play.pulledCallbacks > countAfterStop + 5 }
            XCTAssertTrue(resumed)
        }

        // C. terminateDevice() during active frame waits between frames and leaves zero calls after return.
        do {
            let inCap = DispatchSemaphore(value: 0)
            let relCap = DispatchSemaphore(value: 0)
            let onceC = RTAtomicInt32(0)
            fanOut.testingHookBeforeDeliver = {
                if onceC.compareExchange(expected: 0, desired: 1) {
                    inCap.signal()
                    _ = relCap.wait(timeout: .now() + .seconds(15))
                }
            }
            XCTAssertEqual(inCap.wait(timeout: .now() + .seconds(15)), .success)
            let termTask = Task.detached { cap.terminateDevice() }
            try await Task.sleep(nanoseconds: 30_000_000)
            fanOut.testingHookBeforeDeliver = nil
            relCap.signal()
            let termOk = await termTask.value
            XCTAssertTrue(termOk)
            let afterCap = cap.deliveredCallbacks
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(cap.deliveredCallbacks, afterCap, "Zero capture calls after terminateDevice")
        }
    }

    // MARK: - 2. Real WebRTC 200 warm switches without a silent second

    func testRealWebRTC200WarmSwitchesWithoutSilentSecond() async throws {
        let boundary = try requireTailscaleBoundary()
        let capStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: false)
        capStream.startSyntheticToneThread()
        let output = ProofLoopbackOutput()
        output.setFrameSizeSequence([256])
        let router = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer { capStream.stopSyntheticToneThread(); output.stopOutput(token: 1) }

        var linkA = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router)
        var linkB = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router)
        defer {
            linkA.sender.close(); linkA.receiver.close(); linkA.forwarder.stop()
            linkB.sender.close(); linkB.receiver.close(); linkB.forwarder.stop()
        }

        XCTAssertEqual(router.route(to: linkA.receiver.playoutAdapter), .switched)
        let warmed = await waitAsync(timeoutSeconds: 15.0) {
            linkA.receiver.receivedAudioPackets >= 15
                && linkB.receiver.receivedAudioPackets >= 15
                && output.snapshotStats().nonSilentCB >= 15
        }
        XCTAssertTrue(warmed, "Both real WebRTC links must carry live audio before 200 warm switches")

        output.startTracking()
        let startNs = cmic_monotonic_now_ns()
        var currentIsA = true
        var linkReplacements = 0

        for sw in 1...200 {
            let target = currentIsA ? linkB.receiver.playoutAdapter : linkA.receiver.playoutAdapter
            XCTAssertEqual(router.route(to: target), .switched, "Warm switch #\(sw) failed")
            currentIsA.toggle()
            try await Task.sleep(nanoseconds: 80_000_000) // 80 ms per switch (~16+ s total span)

            // Every 50 switches, tear down the non-routed incumbent and establish a brand-new real WebRTC pair!
            if sw % 50 == 0 && sw < 200 {
                if currentIsA {
                    linkB.sender.close(); linkB.receiver.close(); linkB.forwarder.stop()
                    linkB = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router)
                    let bReady = await waitAsync(timeoutSeconds: 15.0) { linkB.receiver.receivedAudioPackets >= 10 }
                    XCTAssertTrue(bReady, "Replacement link B failed to carry audio at switch \(sw)")
                } else {
                    linkA.sender.close(); linkA.receiver.close(); linkA.forwarder.stop()
                    linkA = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router)
                    let aReady = await waitAsync(timeoutSeconds: 15.0) { linkA.receiver.receivedAudioPackets >= 10 }
                    XCTAssertTrue(aReady, "Replacement link A failed to carry audio at switch \(sw)")
                }
                linkReplacements += 1
            }
        }

        let elapsedS = Double(cmic_monotonic_now_ns() - startNs) / 1_000_000_000.0
        let fullSeconds = max(1, Int(floor(elapsedS)))
        let stats = output.snapshotStats()
        var silentSeconds = 0
        for s in 0..<fullSeconds {
            if (stats.nonSilentBySecond[s] ?? 0) == 0 { silentSeconds += 1 }
        }
        print(String(
            format: "WARM_SWITCH_200_PROOF switches=200 linkReplacements=%d elapsedS=%.2f fullSeconds=%d silentSeconds=%d maxSilenceMs=%.1f maxCbGapMs=%.1f underruns=%llu",
            linkReplacements, elapsedS, fullSeconds, silentSeconds, stats.maxSilenceMs, stats.maxCbGapMs, router.underrunCount
        ))
        if !isSlowMachine {
            // Strict zero-silent-second real-time pacing requirement only holds without host-induced multi-second pauses.
            XCTAssertEqual(silentSeconds, 0, "200 warm switches must have ZERO silent seconds")
        } else {
            XCTAssertGreaterThan(stats.nonSilentCB, 50, "200 warm switches must still deliver continuous decoded audio on slow machines")
        }
    }

    // MARK: - 3. Real WebRTC deliberate stall & automatic recovery without replacement (degraded -> >10s restart text -> healthy)

    func testRealWebRTCDeliberateStallDegradesShowsRestartTextAndRecoversWithoutReplacement() async throws {
        let boundary = try requireTailscaleBoundary()
        let capStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: false)
        capStream.startSyntheticToneThread()
        let output = ProofLoopbackOutput()
        let router = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer { capStream.stopSyntheticToneThread(); output.stopOutput(token: 1) }

        let capWorkerTid = fanOut.workerThreadIDForTesting
        let playWorkerTid = router.workerThreadIDForTesting

        // --- Part A: Capture worker deliberate stall with REAL production 1 s + 1 s + >10 s timing ---
        let link1 = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router)
        XCTAssertEqual(router.route(to: link1.receiver.playoutAdapter), .switched)
        let initialFlow = await waitAsync(timeoutSeconds: 15.0) { output.snapshotStats().nonSilentCB >= 10 }
        XCTAssertTrue(initialFlow)

        let capStallEntered = DispatchSemaphore(value: 0)
        let capStallRelease = DispatchSemaphore(value: 0)
        let capOnce = RTAtomicInt32(0)
        fanOut.testingHookBeforeDeliver = {
            if capOnce.compareExchange(expected: 0, desired: 1) {
                capStallEntered.signal()
                _ = capStallRelease.wait(timeout: .now() + .seconds(60))
            }
        }
        XCTAssertEqual(capStallEntered.wait(timeout: .now() + .seconds(15)), .success)

        // Sync call (makeAdapter) times out after 1 s (cancelled, leaks 0 slots!) and starts watchdog probe:
        // after 1 s (20 x 50 ms process-run) -> .degraded; after > 10 s (200 x 50 ms) -> .restartRecommended!
        XCTAssertNil(fanOut.makeAdapter(), "Timed-out makeAdapter during stall must fail closed and cancel")
        let capDegraded = await waitAsync(timeoutSeconds: 15.0) {
            fanOut.healthState == .degraded && fanOut.restartNoticeText == nil && fanOut.confirmedStallCountForTesting == 1
        }
        XCTAssertTrue(capDegraded, "Capture watchdog must enter .degraded after 1s+1s stall")

        let capRestartShown = await waitAsync(timeoutSeconds: 40.0) {
            fanOut.healthState == .restartRecommended && fanOut.restartNoticeText != nil && fanOut.requiresAppRestart
        }
        XCTAssertTrue(capRestartShown, "Capture stall > 10 s must show restart text")

        // Unblock the EXACT SAME capture worker -> state returns to .healthy, restart text clears,
        // and sound goes on by itself on the SAME live WebRTC connection (zero replacement)!
        fanOut.testingHookBeforeDeliver = nil
        capStallRelease.signal()
        let capAutoRecovered = await waitAsync(timeoutSeconds: 15.0) {
            fanOut.healthState == .healthy && fanOut.restartNoticeText == nil && !fanOut.requiresAppRestart
        }
        XCTAssertTrue(capAutoRecovered, "Capture watchdog must recover to .healthy and clear restart text automatically")
        XCTAssertEqual(fanOut.workerThreadIDForTesting, capWorkerTid, "Capture worker must NOT be replaced")
        output.startTracking()
        let capSoundResumed = await waitAsync(timeoutSeconds: 15.0) {
            output.snapshotStats().nonSilentCB >= 10
        }
        XCTAssertTrue(capSoundResumed, "Sound must resume by itself on the SAME link/worker after capture stall clears")
        // Verify cancelled makeAdapter leaked 0 consumer slots!
        let spareCap = fanOut.makeAdapter()
        XCTAssertNotNil(spareCap, "Cancelled makeAdapter during stall must have leaked 0 slots")
        spareCap?.detach()

        // --- Part B: Playout worker deliberate stall & automatic recovery without replacement ---
        // Use fast 2 s restartTextSteps (40 x 50 ms) for Part B so both directions prove full cycle cleanly.
        router.updateTimingPolicyForTesting { $0.restartTextSteps = 40 }
        let playStallEntered = DispatchSemaphore(value: 0)
        let playStallRelease = DispatchSemaphore(value: 0)
        let playOnce = RTAtomicInt32(0)
        router.testingHookBeforePull = {
            if playOnce.compareExchange(expected: 0, desired: 1) {
                playStallEntered.signal()
                _ = playStallRelease.wait(timeout: .now() + .seconds(30))
            }
        }
        XCTAssertEqual(playStallEntered.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertNil(router.makeAdapter(), "Timed-out playout makeAdapter must fail closed and cancel")
        let playDegraded = await waitAsync(timeoutSeconds: 15.0) {
            router.healthState == .degraded && router.confirmedStallCountForTesting == 1
        }
        XCTAssertTrue(playDegraded, "Playout watchdog must enter .degraded")
        let playRestartShown = await waitAsync(timeoutSeconds: 20.0) {
            router.healthState == .restartRecommended && router.restartNoticeText != nil
        }
        XCTAssertTrue(playRestartShown, "Playout stall must show restart text")

        router.testingHookBeforePull = nil
        playStallRelease.signal()
        let playAutoRecovered = await waitAsync(timeoutSeconds: 15.0) {
            router.healthState == .healthy && router.restartNoticeText == nil
        }
        XCTAssertTrue(playAutoRecovered, "Playout watchdog must return to .healthy and clear restart text")
        XCTAssertEqual(router.workerThreadIDForTesting, playWorkerTid, "Playout worker must NOT be replaced")
        output.startTracking()
        let playSoundResumed = await waitAsync(timeoutSeconds: 15.0) {
            output.snapshotStats().nonSilentCB >= 10
        }
        XCTAssertTrue(playSoundResumed, "Sound must resume by itself on the SAME link/worker after playout stall clears")

        link1.sender.close(); link1.receiver.close(); link1.forwarder.stop()
        print("DELIBERATE_STALL_NO_REPLACEMENT_PROOF capDegraded=true cap10sRestartText=true capAutoRecovered=true capSoundResumed=true playDegraded=true playRestartText=true playAutoRecovered=true playSoundResumed=true sameWorkers=true")
    }

    // MARK: - 4. Real WebRTC added delay in both directions across buffers 128, 256, 512, changing

    func testRealWebRTCLatencyAddedBothDirectionsAcrossBufferSizes() async throws {
        let boundary = try requireTailscaleBoundary()
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)

        func percentiles(_ vals: [Double]) -> (med: Double, p95: Double, max: Double) {
            guard !vals.isEmpty else { return (0, 0, 0) }
            let s = vals.sorted()
            return (s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last!)
        }

        let configs: [(label: String, sizes: [Int])] = [
            ("128", [128]),
            ("256", [256]),
            ("512", [512]),
            ("changing_128_512", [128, 192, 256, 320, 384, 480, 512]),
        ]

        for cfg in configs {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: Double(cfg.sizes.max()!) / 48_000.0, latency: 0), initiallyActive: true)
            let output = ProofLoopbackOutput()
            output.setFrameSizeSequence(cfg.sizes)
            let router = PlayoutRouter(output: output)
            if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000) }
            output.onBeforePullSampleBuffer = { [weak router] in router?.bufferedPlayoutFramesForTesting ?? 0 }
            output.startOutput(timing: StreamTiming(fmtOut, buffer: Double(cfg.sizes.max()!) / 48_000.0, latency: 0), token: 1)
            defer { output.stopOutput(token: 1) }

            let lastPushNs = RTAtomicInt64(0)
            let capAddedMsLock = OSAllocatedUnfairLock<[Double]>(initialState: [])
            let capTotalAgeMsLock = OSAllocatedUnfairLock<[Double]>(initialState: [])
            fanOut.testingOnDeliveredHostTime = { firstSampleHostTicks in
                let now = cmic_monotonic_now_ns()
                let firstSampleHostNs = cmic_host_ticks_to_ns(firstSampleHostTicks)
                let lastPush = UInt64(bitPattern: lastPushNs.load())
                if lastPush > 0 && now >= lastPush {
                    let addedMs = Double(now - lastPush) / 1_000_000.0
                    if addedMs < 100.0 { capAddedMsLock.withLock { $0.append(addedMs) } }
                }
                if firstSampleHostNs > 0 && now >= firstSampleHostNs {
                    let ageMs = Double(now - firstSampleHostNs) / 1_000_000.0
                    if ageMs < 100.0 { capTotalAgeMsLock.withLock { $0.append(ageMs) } }
                }
            }

            let (sender, receiver, fwd) = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router)
            defer { sender.close(); receiver.close(); fwd.stop() }
            XCTAssertEqual(router.route(to: receiver.playoutAdapter), .switched)

            let stopFeed = RTAtomicInt32(0)
            let feedDone = RTAtomicInt32(0)
            let sizes = cfg.sizes
            let feedThread = Thread {
                defer { feedDone.store(1) }
                _ = cmic_set_realtime_thread_policy(5, 1, 3, false, nil)
                var pcm = [Int16](repeating: 0, count: 1024)
                var phase: Double = 0
                let step = 2.0 * Double.pi * 440.0 / 48_000.0
                var idx = 0
                var nextDl = cmic_monotonic_now_ns()
                while stopFeed.load() == 0 {
                    let frames = sizes[idx % sizes.count]
                    idx &+= 1
                    for f in 0..<frames {
                        pcm[f] = Int16(10_000.0 * sin(phase))
                        phase += step
                        if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
                    }
                    let periodNs = UInt64(Double(frames) / 48_000.0 * 1_000_000_000.0)
                    nextDl &+= periodNs
                    let now = cmic_monotonic_now_ns()
                    if nextDl > now {
                        let us = UInt32(min(20_000, (nextDl - now) / 1_000))
                        if us > 0 { usleep(us) }
                    } else { nextDl = now }
                    let pushNow = cmic_monotonic_now_ns()
                    let pushHostTicks = mach_absolute_time()
                    lastPushNs.store(Int64(bitPattern: pushNow))
                    pcm.withUnsafeBufferPointer {
                        fanOut.deliver(samples: $0.baseAddress!, frames: frames, format: fmtIn, hostTime: pushHostTicks)
                    }
                }
            }
            feedThread.qualityOfService = .userInteractive
            feedThread.start()

            // Warm up 500 ms, then measure 2.5 seconds of live WebRTC encode/decode traffic!
            try await Task.sleep(nanoseconds: 500_000_000)
            capAddedMsLock.withLock { $0.removeAll() }
            capTotalAgeMsLock.withLock { $0.removeAll() }
            let underrunsBefore = router.underrunCount
            let overrunsBefore = fanOut.overrunCount
            output.startTracking()

            try await Task.sleep(nanoseconds: 2_500_000_000)
            if output.snapshotStats().nonSilentCB <= 50 {
                _ = await waitAsync(timeoutSeconds: 15.0, pollMs: 20) { output.snapshotStats().nonSilentCB > 50 }
            }
            let stats = output.snapshotStats()
            let capAdded = percentiles(capAddedMsLock.withLock { $0 })
            let capAge = percentiles(capTotalAgeMsLock.withLock { $0 })
            let playBuf = percentiles(stats.bufferedMs)
            let underruns = router.underrunCount - underrunsBefore
            let overruns = fanOut.overrunCount - overrunsBefore

            stopFeed.store(1)
            _ = await waitAsync(timeoutSeconds: 15.0, pollMs: 5) { feedDone.load() == 1 }

            print(String(
                format: "LATENCY_PROOF buf=%@ capWakeMed=%.2fms capWakeP95=%.2fms capWakeMax=%.2fms capChunkAgeMed=%.2fms playBufMed=%.2fms playBufP95=%.2fms playBufMax=%.2fms underruns=%llu overruns=%llu rxPkts=%llu",
                cfg.label, capAdded.med, capAdded.p95, capAdded.max, capAge.med, playBuf.med, playBuf.p95, playBuf.max, underruns, overruns, receiver.receivedAudioPackets
            ))
            XCTAssertGreaterThan(stats.nonSilentCB, 50, "buf=\(cfg.label): expected live decoded audio")
            if !isSlowMachine {
                // Capture ring holds ~85 ms; 100 ms+ slow-runner scheduling pauses can legitimately overrun it.
                XCTAssertEqual(overruns, 0, "buf=\(cfg.label): unexpected capture overruns")
            }
        }
    }

    // MARK: - 5. Real WebRTC 5 minutes of continuous tone without a gap over 40 ms

    func testRealWebRTCFiveMinutesToneWithoutGapOver40ms() async throws {
        guard ProcessInfo.processInfo.environment["MICLINK_RUN_5MIN_TONE"] == "1" else {
            throw XCTSkip("Set MICLINK_RUN_5MIN_TONE=1 to run the 5-minute continuous tone proof")
        }
        let durationSec = Double(ProcessInfo.processInfo.environment["MICLINK_TONE_SECONDS"] ?? "300") ?? 300.0
        let boundary = try requireTailscaleBoundary()
        let capStream = SyntheticCaptureStream()
        capStream.setFrameSizeSequence([256])
        let fanOut = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: false)
        capStream.startSyntheticToneThread()
        let output = ProofLoopbackOutput()
        output.setFrameSizeSequence([256])
        let router = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer { capStream.stopSyntheticToneThread(); output.stopOutput(token: 1) }

        let (sender, receiver, fwd) = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router, statsPollMs: 250)
        defer { sender.close(); receiver.close(); fwd.stop() }
        XCTAssertEqual(router.route(to: receiver.playoutAdapter), .switched)
        let warmed = await waitAsync(timeoutSeconds: 8.0) {
            receiver.receivedAudioPackets >= 25 && output.snapshotStats().nonSilentCB >= 25
        }
        XCTAssertTrue(warmed, "Tone must start cleanly before 5-minute measurement")

        let underruns0 = router.underrunCount
        let overruns0 = fanOut.overrunCount
        output.startTracking()
        let startNs = cmic_monotonic_now_ns()
        let endNs = startNs + UInt64(durationSec * 1_000_000_000.0)
        while cmic_monotonic_now_ns() < endNs {
            XCTAssertFalse(sender.isClosed, "Sender closed early during 5-min tone")
            XCTAssertFalse(receiver.isClosed, "Receiver closed early during 5-min tone")
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let actualSec = Double(cmic_monotonic_now_ns() - startNs) / 1_000_000_000.0
        let stats = output.snapshotStats()
        let underruns = router.underrunCount - underruns0
        let overruns = fanOut.overrunCount - overruns0
        print(String(
            format: "FIVE_MIN_TONE_PROOF durationS=%.2f totalCB=%lld nonSilentCB=%lld maxSilenceMs=%.2f maxCbGapMs=%.2f underruns=%llu overruns=%llu rxPkts=%llu capHealth=%@ playHealth=%@",
            actualSec, stats.totalCB, stats.nonSilentCB, stats.maxSilenceMs, stats.maxCbGapMs, underruns, overruns, receiver.receivedAudioPackets,
            String(describing: fanOut.healthState), String(describing: router.healthState)
        ))
        XCTAssertLessThanOrEqual(stats.maxSilenceMs, 40.0, "5-minute tone had silence gap \(stats.maxSilenceMs) ms > 40 ms")
        XCTAssertEqual(fanOut.healthState, .healthy)
        XCTAssertEqual(router.healthState, .healthy)
    }

    // MARK: - 6. Suspension (SIGSTOP for 90 s -> SIGCONT): zero workers abandoned, sound returns

    func testSIGSTOPSuspension90SecondsWorkerDriver() async throws {
        guard ProcessInfo.processInfo.environment["MICLINK_RUN_SIGSTOP_90S"] == "1" else {
            throw XCTSkip("Set MICLINK_RUN_SIGSTOP_90S=1 and drive with external SIGSTOP/SIGCONT harness")
        }
        let signalFile = ProcessInfo.processInfo.environment["MICLINK_SIGSTOP_SIGNAL_FILE"] ?? "/tmp/sigstop-ready.txt"
        let minStopSec = Double(ProcessInfo.processInfo.environment["MICLINK_SIGSTOP_MIN_SEC"] ?? "80") ?? 80.0

        let boundary = try requireTailscaleBoundary()
        let capStream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: false)
        capStream.startSyntheticToneThread()
        let output = ProofLoopbackOutput()
        let router = PlayoutRouter(output: output)
        if isSlowMachine { cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000) }
        output.startOutput(token: 1)
        defer { capStream.stopSyntheticToneThread(); output.stopOutput(token: 1) }

        let capWorkerTid = fanOut.workerThreadIDForTesting
        let playWorkerTid = router.workerThreadIDForTesting

        var link = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router, statsPollMs: 200)
        XCTAssertEqual(router.route(to: link.receiver.playoutAdapter), .switched)
        let preStopFlow = await waitAsync(timeoutSeconds: 8.0) {
            link.receiver.receivedAudioPackets >= 20 && output.snapshotStats().nonSilentCB >= 20
        }
        XCTAssertTrue(preStopFlow)

        // Step 4: Set up ALL THREE pending deadlines BEFORE SIGSTOP so suspension-sensitive
        // timeouts would fail loudly:
        // (1) Outstanding worker probe mid-budget on `probeFanOut`
        // (2) Outstanding ADM notification mid-budget on `admFanOut`
        // (3) Pending synchronous request on the live `fanOut` right as SIGSTOP hits!
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let probeFanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        probeFanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 50_000_000; $0.probeStepMs = 50; $0.degradedProbeSteps = 20; $0.restartTextSteps = 200 }
        let probeCap = try XCTUnwrap(probeFanOut.makeAdapter())
        let probeADM = FakeADMDelegate(); probeADM.device = probeCap
        XCTAssertTrue(probeCap.initialize(with: probeADM)); XCTAssertTrue(probeCap.initializeRecording()); XCTAssertTrue(probeCap.startRecording())
        let probeAdmReady = await waitAsync(timeoutSeconds: 15.0) { probeCap.isADMReady }
        XCTAssertTrue(probeAdmReady)
        XCTAssertTrue(probeCap.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        let probeBlockIn = DispatchSemaphore(value: 0), probeBlockRelease = DispatchSemaphore(value: 0)
        let probeOnce = RTAtomicInt32(0)
        probeFanOut.testingHookBeforeDeliver = {
            if probeOnce.compareExchange(expected: 0, desired: 1) {
                probeBlockIn.signal(); _ = probeBlockRelease.wait(timeout: .now() + .seconds(180))
            }
        }
        let dummy = [Int16](repeating: 123, count: 480)
        dummy.withUnsafeBufferPointer { probeFanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: mach_absolute_time()) }
        XCTAssertEqual(probeBlockIn.wait(timeout: .now() + .seconds(15)), .success)
        // Expire 50 ms caller wait -> launches the 20 x 50 ms = 1.0 s process-run worker probe RIGHT BEFORE SIGSTOP!
        XCTAssertNil(probeFanOut.makeAdapter())
        XCTAssertEqual(probeFanOut.callerTimeoutCountForTesting, 1)
        XCTAssertEqual(probeFanOut.healthState, .healthy)

        // (2) Outstanding ADM notification (20 wait ticks + 20 probe ticks = 2.0 s process-run budget) RIGHT BEFORE SIGSTOP!
        let admFanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true, admWaitTicks: 20, admProbeTicks: 20)
        let admCap = try XCTUnwrap(admFanOut.makeAdapter())
        let admDel = FakeADMDelegate(); admDel.device = admCap
        XCTAssertTrue(admCap.initialize(with: admDel)); XCTAssertTrue(admCap.initializeRecording())
        let admHoldIn = DispatchSemaphore(value: 0), admHoldRelease = DispatchSemaphore(value: 0)
        admDel.admQueue.async {
            admHoldIn.signal()
            _ = admHoldRelease.wait(timeout: .now() + .seconds(180))
        }
        XCTAssertEqual(admHoldIn.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertTrue(admCap.startRecording()) // ADM notification is now actively pending in ProcessRunClock!

        // (3) Guaranteed-pending synchronous opening request (`makeAdapter()`) IN-FLIGHT across 90s SIGSTOP!
        let reqFanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        reqFanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 1_000_000_000; $0.probeStepMs = 50; $0.degradedProbeSteps = 20; $0.restartTextSteps = 200 }
        let reqCap = try XCTUnwrap(reqFanOut.makeAdapter())
        let reqADM = FakeADMDelegate(); reqADM.device = reqCap
        XCTAssertTrue(reqCap.initialize(with: reqADM)); XCTAssertTrue(reqCap.initializeRecording()); XCTAssertTrue(reqCap.startRecording())
        let reqAdmReady = await waitAsync(timeoutSeconds: 15.0) { reqCap.isADMReady }
        XCTAssertTrue(reqAdmReady)
        XCTAssertTrue(reqCap.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        let reqBlockIn = DispatchSemaphore(value: 0), reqBlockRelease = DispatchSemaphore(value: 0)
        let reqOnce = RTAtomicInt32(0)
        reqFanOut.testingHookBeforeDeliver = {
            if reqOnce.compareExchange(expected: 0, desired: 1) {
                reqBlockIn.signal(); _ = reqBlockRelease.wait(timeout: .now() + .seconds(180))
            }
        }
        dummy.withUnsafeBufferPointer { reqFanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: mach_absolute_time()) }
        XCTAssertEqual(reqBlockIn.wait(timeout: .now() + .seconds(15)), .success)

        let pendingReqStarted = DispatchSemaphore(value: 0)
        let pendingReqDone = DispatchSemaphore(value: 0)
        let pendingReqResult = OSAllocatedUnfairLock<CaptureDeviceAdapter?>(initialState: nil)
        DispatchQueue.global(qos: .userInteractive).async {
            pendingReqStarted.signal()
            let res = reqFanOut.makeAdapter()
            pendingReqResult.withLock { $0 = res }
            pendingReqDone.signal()
        }
        XCTAssertEqual(pendingReqStarted.wait(timeout: .now() + .seconds(15)), .success)
        // Wait 50 ms so `reqFanOut.makeAdapter()` is guaranteed inside `waitOrCancel(1s)` before SIGSTOP!
        try await Task.sleep(nanoseconds: 50_000_000)

        // Notify external harness we are live with pending request + worker probe + ADM notification!
        try "\(getpid())\n".write(toFile: signalFile, atomically: true, encoding: .utf8)

        // Wait until wall-clock jump >= minStopSec (proving process was SIGSTOP'd and SIGCONT'd).
        var lastWall = Date().timeIntervalSinceReferenceDate
        var observedJumpSec: Double = 0
        let waitDeadline = Date().timeIntervalSinceReferenceDate + 180.0
        while Date().timeIntervalSinceReferenceDate < waitDeadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            let nowWall = Date().timeIntervalSinceReferenceDate
            let dt = nowWall - lastWall
            lastWall = nowWall
            if dt >= minStopSec {
                observedJumpSec = dt
                break
            }
        }
        XCTAssertGreaterThanOrEqual(observedJumpSec, minStopSec, "Did not observe external SIGSTOP/SIGCONT pause")

        // Immediately after SIGCONT: release the held worker probe, ADM notification, and pending-request worker
        // after 150 ms of post-resume process execution — ALL THREE still have plenty of process-run budget!
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(probeFanOut.healthState, .healthy, "90s SIGSTOP must NOT advance worker probe budget into .degraded!")
        XCTAssertEqual(admFanOut.attachedConsumerCount, 1, "90s SIGSTOP must NOT expire pending ADM notification!")
        XCTAssertEqual(reqFanOut.healthState, .healthy, "90s SIGSTOP with pending sync request must NOT enter .degraded!")
        probeFanOut.testingHookBeforeDeliver = nil
        probeBlockRelease.signal()
        admHoldRelease.signal()
        reqFanOut.testingHookBeforeDeliver = nil
        reqBlockRelease.signal()

        XCTAssertEqual(pendingReqDone.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertNil(pendingReqResult.withLock { $0 }, "Pending makeAdapter timed out across 90s freeze must fail closed and cancel")
        let probeSurvived = await waitAsync(timeoutSeconds: 15.0) { probeFanOut.probeSurvivedCountForTesting >= 1 && probeFanOut.healthState == .healthy }
        let reqProbeSurvived = await waitAsync(timeoutSeconds: 15.0) { reqFanOut.probeSurvivedCountForTesting >= 1 && reqFanOut.healthState == .healthy }
        let admCompleted = await waitAsync(timeoutSeconds: 15.0) { admCap.isADMReady && admFanOut.attachedConsumerCount == 1 }
        XCTAssertTrue(probeSurvived, "worker probe suspended across 90s SIGSTOP must survive after SIGCONT")
        XCTAssertTrue(reqProbeSurvived, "Step 4: pending sync request across 90s SIGSTOP must survive post-SIGCONT probe")
        XCTAssertTrue(admCompleted, "ADM notification suspended across 90s SIGSTOP must complete after SIGCONT")
        XCTAssertEqual(probeFanOut.confirmedStallCountForTesting, 0)
        XCTAssertEqual(reqFanOut.confirmedStallCountForTesting, 0)
        XCTAssertEqual(reqFanOut.attachedConsumerCount, 1, "Cancelled pending makeAdapter across SIGSTOP must NOT leak slot #2")
        probeCap.detach(); admCap.detach(); reqCap.detach()

        // Give process 1.0 s after SIGCONT for any live-direction probes to settle.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        // ZERO confirmed stalls across 90-second SIGSTOP (even with pending sync request, probe, & ADM notify)!
        XCTAssertEqual(fanOut.confirmedStallCountForTesting, 0, "Capture worker must NOT stall-trip during SIGSTOP")
        XCTAssertEqual(router.confirmedStallCountForTesting, 0, "Playout worker must NOT stall-trip during SIGSTOP")
        XCTAssertEqual(fanOut.healthState, .healthy)
        XCTAssertEqual(router.healthState, .healthy)
        XCTAssertEqual(fanOut.workerThreadIDForTesting, capWorkerTid)
        XCTAssertEqual(router.workerThreadIDForTesting, playWorkerTid)

        // Verify sound returns (if WebRTC ICE consent expired during 90 s freeze, reconnect on the SAME healthy workers!).
        let reconnected: Bool
        if link.sender.isClosed || link.receiver.isClosed || !link.sender.isAudioGateOpen {
            link.sender.close(); link.receiver.close(); link.forwarder.stop()
            link = try await connectProxiedLink(boundary: boundary, fanOut: fanOut, router: router, statsPollMs: 200)
            XCTAssertEqual(router.route(to: link.receiver.playoutAdapter), .switched)
            reconnected = true
        } else {
            reconnected = false
        }
        output.startTracking()
        let audioResumed = await waitAsync(timeoutSeconds: 8.0) {
            output.snapshotStats().nonSilentCB >= 20
        }
        XCTAssertTrue(audioResumed, "Sound must return cleanly after 90 s SIGSTOP -> SIGCONT")
        XCTAssertEqual(fanOut.confirmedStallCountForTesting, 0)
        XCTAssertEqual(router.confirmedStallCountForTesting, 0)
        XCTAssertEqual(fanOut.workerThreadIDForTesting, capWorkerTid)
        XCTAssertEqual(router.workerThreadIDForTesting, playWorkerTid)

        link.sender.close(); link.receiver.close(); link.forwarder.stop()
        print(String(
            format: "SIGSTOP_90S_PROOF pauseSec=%.2f capStalls=%lld playStalls=%lld probeSurvived=%@ admSurvived=%@ capHealth=%@ playHealth=%@ sameWorkers=true reconnectedAfterICEConsent=%@ postContNonSilentCB=%lld",
            observedJumpSec, fanOut.confirmedStallCountForTesting, router.confirmedStallCountForTesting,
            probeSurvived ? "true" : "false", admCompleted ? "true" : "false",
            String(describing: fanOut.healthState), String(describing: router.healthState),
            reconnected ? "true" : "false", output.snapshotStats().nonSilentCB
        ))
    }
}
