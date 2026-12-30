// SPDX-License-Identifier: MIT

#if DEBUG
import ActivityKit
import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os
import UIKit

// MARK: - DEBUG-Only Blackout Transport, Control Echo Probe & Automation Control Bridge
// Excluded from Release builds as a whole file in `project.yml`.

final class DebugBlackoutGate: @unchecked Sendable {
    private struct State {
        var active: Bool = false
        var waiters: [UUID: () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var isActive: Bool {
        lock.withLock { $0.active }
    }

    func setActive(_ active: Bool) {
        let toWake: [() -> Void] = lock.withLock { s in
            s.active = active
            if !active {
                let list = Array(s.waiters.values)
                s.waiters.removeAll()
                return list
            }
            return []
        }
        for cb in toWake {
            cb()
        }
    }

    func waitUntilClear(timeoutMs: UInt64, isCancelled: @escaping @Sendable () -> Bool) async -> Bool {
        if !isActive { return true }
        let waiterID = UUID()
        return await withCheckedContinuation { cont in
            let resolved = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool) -> Void = { cleared in
                let shouldResume = resolved.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                self.lock.withLock { _ = $0.waiters.removeValue(forKey: waiterID) }
                cont.resume(returning: cleared)
            }

            let alreadyClear: Bool = lock.withLock { s in
                if !s.active || isCancelled() {
                    return !s.active
                }
                s.waiters[waiterID] = { finish(true) }
                return false
            }
            if alreadyClear || isCancelled() {
                finish(alreadyClear)
                return
            }

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + .milliseconds(Int(clamping: timeoutMs)))
            timer.setEventHandler {
                timer.cancel()
                finish(false)
            }
            timer.resume()
        }
    }
}

final class DebugBlackoutConnection: SignalingConnection, @unchecked Sendable {
    let connectionID: UUID = UUID()
    let remoteIPv4Hint: String?

    private let gate: DebugBlackoutGate
    private let localAddress: String
    private let interfaceName: String
    private let interfaceIndex: UInt32
    private let remoteAddress: String
    private let port: UInt16
    private let innerFactory: BSDTransportClientFactory
    private let onTCPConnectedHostNs: (@Sendable (UInt64) -> Void)?

    private struct State {
        var closed: Bool = false
        var inner: (any SignalingConnection)?
        var closeWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    init(
        gate: DebugBlackoutGate,
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        remoteAddress: String,
        port: UInt16,
        innerFactory: BSDTransportClientFactory,
        onTCPConnectedHostNs: (@Sendable (UInt64) -> Void)? = nil
    ) {
        self.gate = gate
        self.localAddress = localAddress
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.remoteAddress = remoteAddress
        self.port = port
        self.remoteIPv4Hint = remoteAddress
        self.innerFactory = innerFactory
        self.onTCPConnectedHostNs = onTCPConnectedHostNs
    }

    var isClosedSnapshot: Bool {
        lock.withLock { $0.closed || ($0.inner?.isClosedSnapshot ?? false) }
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        await connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider).asBoundaryResult
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        if gate.isActive {
            let startNs = DispatchTime.now().uptimeNanoseconds
            let cleared = await gate.waitUntilClear(timeoutMs: timeoutMs) { [weak self] in
                self?.lock.withLock { $0.closed } ?? true
            }
            if lock.withLock({ $0.closed }) || Task.isCancelled {
                return .cancelled(connectStarted: true)
            }
            guard cleared else {
                return .transient(connectStarted: true, failure: .timeout)
            }
            let elapsedMs = (DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000
            let remaining = timeoutMs > elapsedMs ? (timeoutMs - elapsedMs) : 1
            return await connectReal(timeoutMs: remaining, interfaceProvider: interfaceProvider)
        }
        return await connectReal(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
    }

    private func connectReal(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        let conn: any SignalingConnection
        do {
            conn = try innerFactory.makeConnection(
                localAddress: localAddress,
                interfaceName: interfaceName,
                interfaceIndex: interfaceIndex,
                remoteAddress: remoteAddress,
                port: port
            )
        } catch let failure as SignalFailure {
            return failure == .boundaryViolation ? .boundaryViolation : .transient(connectStarted: false, failure: failure)
        } catch {
            return .transient(connectStarted: false, failure: .unavailable)
        }

        let installed = lock.withLock { s -> Bool in
            if s.closed { return false }
            s.inner = conn
            return true
        }
        guard installed else {
            conn.close()
            return .cancelled(connectStarted: false)
        }
        let result = await conn.connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
        if case .connected = result {
            onTCPConnectedHostNs?(DebugHostClock.nowNs())
        }
        return result
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        guard let conn = lock.withLock({ $0.inner }) else { return .failure(.cancelled) }
        return await conn.readFrame(timeoutMs: timeoutMs)
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        guard let conn = lock.withLock({ $0.inner }) else { return .failure(.cancelled) }
        return await conn.writeFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs)
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        guard let conn = lock.withLock({ $0.inner }) else {
            completion(.failure(.cancelled))
            return
        }
        conn.enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs, completion: completion)
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        guard let conn = lock.withLock({ $0.inner }) else { return .cancelled }
        return await conn.startDisconnectWatch(onEvent: onEvent)
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        lock.withLock({ $0.inner })?.checkLiveBeforeTicketTransfer() ?? .cancelled
    }

    func stopDisconnectWatch() {
        lock.withLock({ $0.inner })?.stopDisconnectWatch()
    }

    func close() {
        let (conn, waiters) = lock.withLock { s -> ((any SignalingConnection)?, [CheckedContinuation<Void, Never>]) in
            s.closed = true
            let c = s.inner
            let w = s.closeWaiters
            s.closeWaiters.removeAll()
            return (c, w)
        }
        conn?.close()
        for w in waiters { w.resume() }
    }

    func closeAndWaitForDescriptorClosed() async {
        let conn = lock.withLock { s -> (any SignalingConnection)? in
            s.closed = true
            return s.inner
        }
        if let conn {
            await conn.closeAndWaitForDescriptorClosed()
        }
    }
}

struct DebugBlackoutClientFactory: SignalingTransportClientFactory {
    let gate: DebugBlackoutGate
    let onTCPConnectedHostNs: (@Sendable (UInt64) -> Void)?
    let inner = BSDTransportClientFactory()

    func makeConnection(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        remoteAddress: String,
        port: UInt16
    ) throws -> any SignalingConnection {
        DebugBlackoutConnection(
            gate: gate,
            localAddress: localAddress,
            interfaceName: interfaceName,
            interfaceIndex: interfaceIndex,
            remoteAddress: remoteAddress,
            port: port,
            innerFactory: inner,
            onTCPConnectedHostNs: onTCPConnectedHostNs
        )
    }
}

enum DebugToneEnvelopeMode: String, Sendable {
    case off
    case speech
    case sweep
    case silent
    case fixed
}

struct DebugToneEnvelopeConfig: Sendable {
    var mode: DebugToneEnvelopeMode = .off
    var fixedDBFS: Float = -20.0
    var startedHostNs: UInt64 = 0
}

@MainActor
final class DebugPiPTrialHostView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

/// Minimal video-only PiP trial harness (DEBUG only) to empirically verify whether
/// `AVPictureInPictureController.startPictureInPicture()` can start from a background
/// `LiveActivityIntent` or requires bringing the app to foreground first.
/// Never touches `AVAudioSession` and carries zero audio.
@MainActor
final class DebugPiPTrialHarness: NSObject, FloatingWindowControlling, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private let hostView: DebugPiPTrialHostView
    private var pipController: AVPictureInPictureController?
    private(set) var events: [[String: Any]] = []
    private(set) var didStartCount: Int = 0
    private(set) var failedCount: Int = 0
    private(set) var lastFailureDescription: String?

    override init() {
        self.hostView = DebugPiPTrialHostView(frame: CGRect(x: 8, y: 120, width: 120, height: 68))
        super.init()
        hostView.alpha = 0.02
        hostView.isUserInteractionEnabled = false
        hostView.displayLayer.videoGravity = .resizeAspect
        hostView.displayLayer.preventsDisplaySleepDuringVideoPlayback = false
    }

    var isFloatingWindowSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    var isFloatingWindowOpen: Bool {
        pipController?.isPictureInPictureActive ?? false
    }

    func attachToKeyWindow() -> [String: Any] {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first
        else {
            return ["ok": false, "error": "no key window"]
        }
        if hostView.superview == nil {
            window.addSubview(hostView)
            window.layoutIfNeeded()
        }
        enqueueSolidFrame()
        if pipController == nil && AVPictureInPictureController.isPictureInPictureSupported() {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: hostView.displayLayer,
                playbackDelegate: self
            )
            let ctrl = AVPictureInPictureController(contentSource: source)
            ctrl.delegate = self
            ctrl.requiresLinearPlayback = true
            ctrl.canStartPictureInPictureAutomaticallyFromInline = false
            ctrl.invalidatePlaybackState()
            pipController = ctrl
        }
        record(event: "attached")
        return statusDictionary()
    }

    @discardableResult
    func requestOpenFloatingWindow() -> Bool {
        enqueueSolidFrame()
        let appState = Self.appStateName(UIApplication.shared.applicationState)
        guard let pipController else {
            record(event: "attempt_no_controller", extra: ["appState": appState])
            return false
        }
        let possible = pipController.isPictureInPicturePossible
        let active = pipController.isPictureInPictureActive
        record(event: "attempt_start", extra: [
            "appState": appState,
            "isPossible": possible,
            "isActive": active,
        ])
        if active { return true }
        pipController.startPictureInPicture()
        return possible
    }

    func stopAndDetach() {
        pipController?.stopPictureInPicture()
        pipController?.delegate = nil
        pipController = nil
        hostView.removeFromSuperview()
    }

    func statusDictionary() -> [String: Any] {
        [
            "ok": true,
            "isSupported": AVPictureInPictureController.isPictureInPictureSupported(),
            "hasController": pipController != nil,
            "isPossible": pipController?.isPictureInPicturePossible ?? false,
            "isActive": pipController?.isPictureInPictureActive ?? false,
            "isSuspended": pipController?.isPictureInPictureSuspended ?? false,
            "appState": Self.appStateName(UIApplication.shared.applicationState),
            "didStartCount": didStartCount,
            "failedCount": failedCount,
            "lastFailure": lastFailureDescription as Any,
            "events": events,
        ]
    }

    private func enqueueSolidFrame() {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pb = pixelBuffer
        else { return }

        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, 0x30, CVPixelBufferGetBytesPerRow(pb) * 180)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &formatDesc) == noErr,
              let desc = formatDesc
        else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr,
              let sb = sampleBuffer
        else { return }

        if hostView.displayLayer.sampleBufferRenderer.status == .failed {
            hostView.displayLayer.sampleBufferRenderer.flush()
        }
        hostView.displayLayer.sampleBufferRenderer.enqueue(sb)
    }

    private func record(event: String, extra: [String: Any] = [:]) {
        var entry: [String: Any] = [
            "event": event,
            "hostNs": DebugHostClock.nowNs(),
            "appState": Self.appStateName(UIApplication.shared.applicationState),
        ]
        for (k, v) in extra { entry[k] = v }
        events.append(entry)
        if events.count > 40 {
            events.removeFirst(events.count - 40)
        }
    }

    private static func appStateName(_ state: UIApplication.State) -> String {
        switch state {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated { record(event: "willStart") }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            didStartCount += 1
            record(event: "didStart")
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let desc = String(describing: error)
        MainActor.assumeIsolated {
            failedCount += 1
            lastFailureDescription = desc
            record(event: "failedToStart", extra: ["error": desc])
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated { record(event: "willStop") }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated { record(event: "didStop") }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(seconds: 86_400, preferredTimescale: 600))
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    nonisolated func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }
}

final class iPadDebugState: @unchecked Sendable {
    let blackoutGate = DebugBlackoutGate()
    let lastTCPConnectedHostNs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    let snapshotDeliveryDelayMs = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    let pendingPermissionContinuation = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
    let toneEnvelope = OSAllocatedUnfairLock<DebugToneEnvelopeConfig>(initialState: DebugToneEnvelopeConfig())
    let simulateSendingLinkForSoak = OSAllocatedUnfairLock<Bool>(initialState: false)
    @MainActor var pipTrialHarness: DebugPiPTrialHarness?
    var server: DebugUnixControlServer?
    var debugPiPController: AVPictureInPictureController?
    var debugPiPDisplayLayer: AVSampleBufferDisplayLayer?

    func stop() {
        server?.stop()
        server = nil
    }
}

// MARK: - SenderEffectRunner DEBUG Helpers (Blackout, Stage Timings, Raw RTT, Control Echo)

extension SenderEffectRunner {
    public func setDebugBlackout(active: Bool, severOldLinks: Bool) {
        performOnRunnerSync {
            let nowMs = self.clock.nowMs()
            if active {
                for (id, entry) in self.links {
                    self.debugSeveredLinks.insert(id)
                    entry.rtcLink?.setGate(false)
                }
                self.diagnostics.record(
                    monotonicMs: nowMs,
                    category: "blackout",
                    detail: "start severed=\(self.debugSeveredLinks.count)"
                )
            } else {
                if !severOldLinks {
                    for id in self.debugSeveredLinks {
                        self.links[id]?.rtcLink?.setGate(true)
                    }
                    self.debugSeveredLinks.removeAll()
                }
                self.diagnostics.record(
                    monotonicMs: nowMs,
                    category: "blackout",
                    detail: "end severOldLinks=\(severOldLinks) remainingSevered=\(self.debugSeveredLinks.count)"
                )
            }
        }
    }

    /// Translates outbound control sequence numbers by `debugControlEchoByLink[id].outboundSeqOffset`
    /// so DEBUG `Control.ping(seq, ns)` probes advance wire sequence numbers strictly monotonically
    /// without ever conflicting with `SenderMachine`'s own sequence counter or `RTCLink`'s stale-seq drop.
    func translateDebugOutboundControlLocked(linkID: UUID, control: Control) -> Control {
        var echo = debugControlEchoByLink[linkID] ?? DebugControlEchoState()
        defer { debugControlEchoByLink[linkID] = echo }
        switch control {
        case let .state(seq, ack, capture, muted, muteRev):
            echo.lastMachineSeq = max(echo.lastMachineSeq, seq)
            let wireSeq = seq &+ echo.outboundSeqOffset
            echo.wireToMachineSeq.append((wire: wireSeq, machine: seq))
            if echo.wireToMachineSeq.count > 128 {
                echo.wireToMachineSeq.removeFirst(echo.wireToMachineSeq.count - 128)
            }
            return .state(seq: wireSeq, ack: ack, capture: capture, muted: muted, muteRev: muteRev)
        case let .bye(seq, reason):
            echo.lastMachineSeq = max(echo.lastMachineSeq, seq)
            let wireSeq = seq &+ echo.outboundSeqOffset
            return .bye(seq: wireSeq, reason: reason)
        default:
            return control
        }
    }

    /// Intercepts inbound `.pong` to resolve waiting DEBUG control-echo RTT probes, and maps
    /// inbound `.health(ack:)` from wire sequence space back to `SenderMachine` sequence space.
    func handleDebugInboundControlLocked(linkID: UUID, control: Control) -> Control {
        guard var echo = debugControlEchoByLink[linkID] else { return control }
        switch control {
        case let .pong(_, ns):
            if let cont = echo.pendingPings.removeValue(forKey: ns) {
                debugControlEchoByLink[linkID] = echo
                let nowHostNs = DebugHostClock.nowNs()
                let rttMs = nowHostNs >= ns ? Double(nowHostNs - ns) / 1_000_000.0 : 0.0
                cont.resume(returning: rttMs)
            }
            return control
        case let .health(seq, ack, rx, selected, output):
            guard echo.outboundSeqOffset > 0 else { return control }
            var mappedAck = ack
            if let match = echo.wireToMachineSeq.last(where: { $0.wire <= ack }) {
                mappedAck = match.machine
            } else if ack > echo.lastMachineSeq {
                mappedAck = echo.lastMachineSeq
            }
            return .health(seq: seq, ack: mappedAck, rx: rx, selected: selected, output: output)
        default:
            return control
        }
    }

    /// Sends one timestamped `Control.ping(seq, ns)` on the active link and waits for `Control.pong`.
    func sendSingleDebugControlEcho(timeoutMs: UInt64 = 1_500) async -> Double? {
        await withCheckedContinuation { cont in
            runnerQueue.async {
                guard let activeID = self.machine.state.active?.id,
                      let rtcLink = self.links[activeID]?.rtcLink
                else {
                    cont.resume(returning: nil)
                    return
                }
                var echo = self.debugControlEchoByLink[activeID] ?? DebugControlEchoState()
                echo.outboundSeqOffset &+= 1
                let wireSeq = max(echo.lastMachineSeq, 1) &+ echo.outboundSeqOffset
                let sentHostNs = DebugHostClock.nowNs()
                // Ensure uniqueness if two calls happen within the same nanosecond.
                var nonceNs = sentHostNs
                while echo.pendingPings[nonceNs] != nil {
                    nonceNs &+= 1
                }
                echo.pendingPings[nonceNs] = cont
                self.debugControlEchoByLink[activeID] = echo

                let ok = rtcLink.sendControl(.ping(seq: wireSeq, ns: nonceNs))
                if !ok {
                    if var currentEcho = self.debugControlEchoByLink[activeID],
                       let pending = currentEcho.pendingPings.removeValue(forKey: nonceNs)
                    {
                        self.debugControlEchoByLink[activeID] = currentEcho
                        pending.resume(returning: nil)
                    }
                    return
                }

                let timer = DispatchSource.makeTimerSource(queue: self.runnerQueue)
                timer.schedule(deadline: .now() + .milliseconds(Int(clamping: timeoutMs)))
                timer.setEventHandler { [weak self] in
                    timer.cancel()
                    guard let self,
                          var currentEcho = self.debugControlEchoByLink[activeID],
                          let pending = currentEcho.pendingPings.removeValue(forKey: nonceNs)
                    else { return }
                    self.debugControlEchoByLink[activeID] = currentEcho
                    pending.resume(returning: nil)
                }
                timer.resume()
            }
        }
    }

    /// Runs `count` sequential timestamped `Control.ping`/`pong` probes on the active link.
    public func measureDebugControlEchoRTT(count: Int = 20, intervalMs: UInt64 = 100, timeoutMs: UInt64 = 1_500) async -> [Double] {
        let clampedCount = max(1, min(100, count))
        var samples: [Double] = []
        samples.reserveCapacity(clampedCount)
        for i in 0..<clampedCount {
            if let rtt = await sendSingleDebugControlEcho(timeoutMs: timeoutMs) {
                samples.append(rtt)
            }
            if i + 1 < clampedCount && intervalMs > 0 {
                try? await Task.sleep(for: .milliseconds(intervalMs))
            }
        }
        return samples
    }

    func markDebugUISendingApplied(epoch: UInt64, linkID: UUID?, appliedHostNs: UInt64) {
        runnerQueue.async {
            guard !self.isShutDown,
                  var t = self.debugCurrentStageTiming,
                  t.epoch == epoch,
                  t.firstUISendingAppliedHostNs == nil
            else { return }
            if let linkID, let timingLinkID = t.linkID, timingLinkID != linkID {
                return
            }
            t.firstUISendingAppliedHostNs = appliedHostNs
            self.debugCurrentStageTiming = t
        }
    }

    func debugStageTimingsSnapshot() -> (current: SenderStageTimingSnapshot?, recent: [SenderStageTimingSnapshot], revoke: SenderRevokeTimingSnapshot) {
        performOnRunnerSync {
            var rev = self.debugRevokeTiming
            rev.lastDeliveredMicPCMHostNs = self.debugLastDeliveredMicPCMHostNsProvider()
            return (self.debugCurrentStageTiming, self.debugRecentStageTimings, rev)
        }
    }

    func debugActiveLinkAuthSnapshot() -> (runnerGateOpen: Bool, verified: Bool, gateOpen: Bool) {
        performOnRunnerSync {
            guard let id = self.machine.state.active?.id ?? self.machine.state.staged?.id,
                  let entry = self.links[id] else {
                return (false, false, false)
            }
            if let prod = entry.rtcLink as? ProductionSenderRTCLink {
                return (entry.isGateOpen, prod.link.isBoundaryVerified, prod.link.isAudioGateOpen)
            }
            return (entry.isGateOpen, false, false)
        }
    }

    func debugActiveLinkRawStats() -> (linkID: UUID?, stats: RTCStatisticsSnapshot?, rttIsOld: Bool, pairResponseAgeMs: UInt64?) {
        performOnRunnerSync {
            guard let id = self.machine.state.active?.id ?? self.machine.state.staged?.id else {
                return (nil, nil, false, nil)
            }
            let stats = self.links[id]?.rtcLink?.lastStatistics
            let freshness = self.debugObserveRTTFreshnessLocked(linkID: id, stats: stats)
            return (id, stats, freshness.isOld, freshness.responseAgeMs)
        }
    }
}

extension iPadAppComposer {
    static func debugKeychainServiceOverride() -> String? {
        guard let svc = ProcessInfo.processInfo.environment["MICLINK_DEBUG_KEYCHAIN_SERVICE"],
              !svc.isEmpty
        else {
            return nil
        }
        return svc
    }

    static func makeDebugConnectionFactory(debugState: iPadDebugState) -> any SignalingTransportClientFactory {
        DebugBlackoutClientFactory(gate: debugState.blackoutGate) { ts in
            debugState.lastTCPConnectedHostNs.withLock { $0 = ts }
        }
    }

    /// DEBUG-only helper for simulator soak tests without a live remote Mac: projects a confirmed
    /// healthy sending link while keeping real `MicrophoneCapture`, real `SenderEffectRunner` mute
    /// state, and real `LiveActivityManager` / `ActivityKit` execution.
    func debugEffectiveLiveActivityModel(
        baseModel: iPadSenderModel,
        snapshot: SenderRunnerSnapshot
    ) -> iPadSenderModel {
        guard debugState.simulateSendingLinkForSoak.withLock({ $0 }),
              baseModel.wanted,
              snapshot.machine.state.captureStarted
        else {
            return baseModel
        }
        return iPadSenderModel(
            pairedMac: baseModel.pairedMac ?? SenderStateCatalog.pairedMac,
            wanted: baseModel.wanted,
            foreground: baseModel.foreground,
            muted: snapshot.confirmedCaptureMuted,
            everConnected: true,
            capture: baseModel.capture,
            inputLevelDBFS: baseModel.inputLevelDBFS,
            connectionPhase: .connected,
            activeLink: SenderStateCatalog.healthyLink,
            networkQuality: SenderStateCatalog.goodNetwork,
            settings: baseModel.settings
        )
    }

    /// DEBUG-only simulator tone envelope modulator used to evaluate Live Activity waveform
    /// update rates and record compact island tone-level changes without modifying `MicCapture`.
    /// Only modulates when real `capture.levelDBFS` is active (above silence threshold), so
    /// mute, pause, and stop always remain silent.
    func debugModulatedLevelDBFS(rawLevelDBFS: Float) -> Float? {
        let cfg = debugState.toneEnvelope.withLock { $0 }
        guard cfg.mode != .off else { return nil }
        guard rawLevelDBFS.isFinite, rawLevelDBFS > Float(MicLinkActivityAttributes.ContentState.silenceThresholdDBFS) else {
            return -120.0
        }
        let elapsedSec = Double(DebugHostClock.nowNs() &- cfg.startedHostNs) / 1_000_000_000.0
        switch cfg.mode {
        case .off:
            return nil
        case .silent:
            return -120.0
        case .fixed:
            return cfg.fixedDBFS
        case .sweep:
            // Smooth continuous sine wave across -52...-8 dBFS at ~0.5 Hz for rate measurement.
            let phase = (sin(elapsedSec * 2.0 * Double.pi * 0.55) + 1.0) * 0.5
            let dbfs = -52.0 + phase * 44.0
            return Float(dbfs)
        case .speech:
            // Repeating 8-second cycle: 1.6s silence -> 4.8s speech-like syllables -> 1.6s silence.
            let cycle = elapsedSec.truncatingRemainder(dividingBy: 8.0)
            if cycle < 1.6 || cycle >= 6.4 {
                return -120.0
            }
            let t = cycle - 1.6
            let syllable = abs(sin(t * Double.pi * 1.45)) * (0.45 + 0.55 * abs(sin(t * Double.pi * 0.62 + 0.5)))
            if syllable < 0.14 {
                return -120.0
            }
            let dbfs = -50.0 + syllable * 42.0
            return Float(dbfs)
        }
    }

    func startDebugControlServerIfConfigured() {
        guard let sockPath = ProcessInfo.processInfo.environment["MICLINK_DEBUG_CTL_SOCK"],
              !sockPath.isEmpty
        else {
            return
        }
        let server = DebugUnixControlServer(socketPath: sockPath, queueLabel: "do.claude.skymic.debugctl") { [weak self] requestData in
            guard let self else {
                return Data("{\"ok\":false,\"error\":\"deallocated\"}\n".utf8)
            }
            return await self.handleDebugCommandData(requestData)
        }
        server.start()
        self.debugState.server = server
    }

    private func handleDebugCommandData(_ requestData: Data) async -> Data {
        let responseDict: [String: Any]
        if let obj = try? JSONSerialization.jsonObject(with: requestData) as? [String: Any] {
            responseDict = await handleDebugCommand(obj)
        } else {
            responseDict = ["ok": false, "error": "invalid json"]
        }
        var sanitized: [String: Any] = [:]
        for (k, v) in responseDict {
            if v is NSNull { continue }
            if JSONSerialization.isValidJSONObject([k: v]) {
                sanitized[k] = v
            } else {
                sanitized[k] = "\(v)"
            }
        }
        var outData = (try? JSONSerialization.data(withJSONObject: sanitized)) ?? Data("{\"ok\":false}".utf8)
        outData.append(UInt8(ascii: "\n"))
        return outData
    }

    func handleDebugCommand(_ request: [String: Any]) async -> [String: Any] {
        let cmd = request["cmd"] as? String ?? ""
        switch cmd {
        case "ping":
            return [
                "ok": true,
                "pid": Int(getpid()),
                "simTone": MicrophoneCapture.isSimulatorToneEnabled,
                "hostNs": DebugHostClock.nowNs(),
            ]

        case "state":
            let snap = runner.currentSnapshot()
            applyRunnerSnapshot(snap)
            let st = snap.machine.state
            let capCounters = MicrophoneCapture.resourceCounters()
            let activeLinkAuth = runner.debugActiveLinkAuthSnapshot()
            let timings = runner.debugStageTimingsSnapshot()
            let activeOutbound = runner.debugActiveLinkOutboundMetrics()
            let perLinkOutbound = runner.debugPerLinkOutboundAccounting()
            let haltRefusals = snap.machine.lastHaltRefusals
                .sorted { lhs, rhs in
                    if lhs.value != rhs.value { return lhs.value < rhs.value }
                    return lhs.key.uuidString < rhs.key.uuidString
                }
                .map { entry -> [String: Any] in
                    ["attemptID": entry.key.uuidString, "monotonicMs": entry.value]
                }
            let pairingResultName: String?
            if case .result(let r) = pairingModel.step {
                pairingResultName = r.diagnosticCaseName
            } else {
                pairingResultName = nil
            }
            return [
                "ok": true,
                "pid": Int(getpid()),
                "monotonicMs": snap.nowMs,
                "hostNs": DebugHostClock.nowNs(),
                "simulatorTone": MicrophoneCapture.isSimulatorToneEnabled,
                "wanted": st.wanted,
                "foreground": st.foreground,
                "uiApplicationState": UIApplication.shared.applicationState.rawValue,
                "muted": st.muted,
                "muteRevision": st.muteRevision,
                "captureMuted": capture.muted,
                "captureMuteHistory": runner.debugCaptureMuteHistorySnapshot(),
                "permission": "\(st.permission)",
                "captureStarted": st.captureStarted,
                "everConnected": st.everConnected,
                "capture": CaptureStateWireName.name(for: st.capture),
                "runningCaptureUnits": capCounters.runningCaptureUnits,
                "maxRunningCaptureUnits": capCounters.maxRunningCaptureUnits,
                "connectionStatus": "\(snap.machine.connectionStatus)",
                "connectionPhase": "\(model.connectionPhase)",
                "isConnected": snap.machine.isConnected,
                "isSending": snap.machine.isSending(at: snap.nowMs),
                "primaryStatusTitle": model.primaryStatusTitle,
                "primaryStatusBadge": model.primaryStatusBadge,
                "pairedMacName": currentPeer?.name as Any,
                "pairedMacEndpoint": currentPeer?.endpoint as Any,
                "pairedMacRevision": currentPeer?.revision.uuidString as Any,
                "activeLinkID": st.active?.id.uuidString as Any,
                "activePhase": st.active.map { "\($0.phase)" } as Any,
                "activeChosen": st.active?.chosen ?? false,
                "activeOutput": st.active?.output ?? false,
                "activeRx": st.active?.rx ?? 0,
                "stagedLinkID": st.staged?.id.uuidString as Any,
                "stagedPhase": st.staged.map { "\($0.phase)" } as Any,
                "captureHealthState": fanOut.map { "\($0.healthState)" } ?? "none",
                "captureCallerTimeouts": fanOut?.debugCallerTimeoutCount ?? 0,
                "captureWorkerProgress": fanOut?.debugWorkerProgressCount ?? 0,
                "captureStreamActive": fanOut?.isStreamActive ?? false,
                "captureInputCallbacks": fanOut?.totalInputCallbacks ?? 0,
                "activeLinkRunnerGateOpen": activeLinkAuth.runnerGateOpen,
                "activeLinkVerified": activeLinkAuth.verified,
                "activeLinkGateOpen": activeLinkAuth.gateOpen,
                "txPackets": snap.txAudioPackets,
                "activeRTPPacketsSent": activeOutbound.rtpPacketsSent,
                "activePCMDeliveredCallbacks": activeOutbound.pcmDeliveredCallbacks,
                "activePCMDeliveredFrames": activeOutbound.pcmDeliveredFrames,
                "perLinkOutbound": perLinkOutbound.map { $0.toDictionary() },
                "inputLevelDBFS": snap.inputLevelDBFS,
                "violations": st.violations,
                "refusalCount": st.refusals.count,
                "haltRefusals": haltRefusals,
                "haltRefusalCount": snap.machine.lastHaltRefusals.count,
                "haltRefusalSpanMs": snap.machine.lastHaltRefusalSpanMs,
                "message": st.message as Any,
                "terminalReason": snap.machine.terminalReason?.diagnosticSummary as Any,
                "haltReason": snap.haltReason.map { "\($0)" } as Any,
                "recoveryReason": snap.recoveryReason.map { "\($0)" } as Any,
                "pairingStep": pairingModel.step.caseName,
                "pairingResult": pairingResultName as Any,
                "isPairingPresented": isPairingPresented,
                "revokeTiming": timings.revoke.toDictionary(),
            ]

        case "stage_timings":
            let t = runner.debugStageTimingsSnapshot()
            let perLinkOutbound = runner.debugPerLinkOutboundAccounting()
            return [
                "ok": true,
                "hostNs": DebugHostClock.nowNs(),
                "current": t.current?.toDictionary() as Any,
                "recent": t.recent.map { $0.toDictionary() },
                "revoke": t.revoke.toDictionary(),
                "perLinkOutbound": perLinkOutbound.map { $0.toDictionary() },
            ]

        case "rtt_stats":
            let nowHost = DebugHostClock.nowNs()
            let (linkID, stats, rttIsOld, pairResponseAgeMs) = runner.debugActiveLinkRawStats()
            var d: [String: Any] = [
                "ok": true,
                "hostNs": nowHost,
                "linkID": linkID?.uuidString as Any,
                "rttIsOld": rttIsOld,
                "pairResponseAgeMs": pairResponseAgeMs as Any,
            ]
            if let s = stats {
                d["roundTripTimeMs"] = s.roundTripTimeMs as Any
                d["rttSource"] = s.rttSource.rawValue
                d["selectedPairCurrentRTTMs"] = s.selectedPairCurrentRTTMs as Any
                d["remoteInboundRTTMs"] = s.remoteInboundRTTMs as Any
                d["remoteInboundTimestampUs"] = s.remoteInboundTimestampUs as Any
                d["capturedHostNs"] = s.capturedHostNs
                d["statsAgeMs"] = s.ageMs(atHostNs: nowHost)
                d["reportTimestampUs"] = s.timestampUs
                d["jitterMs"] = s.jitterMs as Any
                d["txPackets"] = s.outboundAudio?.packetsSent as Any
                if let pair = s.transport?.selectedPair {
                    d["selectedPairKey"] = "\(pair.localAddress):\(pair.localPort)->\(pair.remoteAddress):\(pair.remotePort)"
                    d["pairTotalRTTMs"] = pair.totalRoundTripTimeMs as Any
                    d["pairResponsesReceived"] = pair.responsesReceived as Any
                    d["pairRequestsSent"] = pair.requestsSent as Any
                    d["pairStatTimestampUs"] = pair.statTimestampUs as Any
                    d["pairState"] = pair.state as Any
                    d["pairNominated"] = pair.nominated
                }
            }
            return d

        case "control_echo_rtt":
            let count = (request["count"] as? Int) ?? 20
            let intervalMs = UInt64((request["intervalMs"] as? Int) ?? 100)
            let samples = await runner.measureDebugControlEchoRTT(count: count, intervalMs: intervalMs)
            return [
                "ok": true,
                "requested": count,
                "received": samples.count,
                "samplesMs": samples,
            ]

        case "reset_counters":
            MicrophoneCapture.resetResourceHighWaterMarks()
            return ["ok": true]

        case "reset_revoke_timing":
            runner.resetDebugRevokeTiming()
            return ["ok": true, "hostNs": DebugHostClock.nowNs()]

        case "reset_mute_history":
            runner.resetDebugCaptureMuteHistory(seedCurrent: true)
            return ["ok": true, "captureMuteHistory": runner.debugCaptureMuteHistorySnapshot()]

        case "signal_mode":
            #if targetEnvironment(simulator)
            if let raw = request["mode"] as? String {
                if raw == "chirp" {
                    MicrophoneCapture.setSimulatorSignalMode(.distinctChirps)
                } else if raw == "tone" {
                    MicrophoneCapture.setSimulatorSignalMode(.tone440Hz)
                } else {
                    return ["ok": false, "error": "unknown signal mode \(raw)"]
                }
            }
            return [
                "ok": true,
                "mode": MicrophoneCapture.simulatorSignalMode.rawValue,
                "chirpDurationSamples": SimulatorChirpTemplates.durationSamples,
                "sampleRate": SimulatorChirpTemplates.sampleRate,
                "templateCount": SimulatorChirpTemplates.templateFrequenciesHz.count,
            ]
            #else
            return ["ok": false, "error": "simulator only"]
            #endif

        case "chirp_events":
            #if targetEnvironment(simulator)
            let events = MicrophoneCapture.simulatorChirpEvents().map { ev -> [String: Any] in
                [
                    "index": ev.index,
                    "templateID": ev.templateID,
                    "onsetHostNs": ev.onsetHostNs,
                    "sampleRate": ev.sampleRate,
                    "offsetInBuffer": ev.offsetInBuffer,
                    "framesInBuffer": ev.framesInBuffer,
                ]
            }
            return [
                "ok": true,
                "mode": MicrophoneCapture.simulatorSignalMode.rawValue,
                "hostNs": DebugHostClock.nowNs(),
                "droppedEvents": MicrophoneCapture.simulatorDroppedChirpEvents,
                "events": events,
            ]
            #else
            return ["ok": false, "error": "simulator only"]
            #endif

        case "reset_chirp_events":
            #if targetEnvironment(simulator)
            MicrophoneCapture.resetSimulatorChirpEvents()
            return ["ok": true, "hostNs": DebugHostClock.nowNs()]
            #else
            return ["ok": false, "error": "simulator only"]
            #endif

        case "clear_debug_store":
            guard Self.debugKeychainServiceOverride() != nil else {
                return ["ok": false, "error": "refused without MICLINK_DEBUG_KEYCHAIN_SERVICE"]
            }
            do {
                let loaded = try pairingStore.load()
                for rec in loaded.active {
                    _ = try pairingStore.remove(revision: rec.revision, clearPending: true)
                }
                if let pending = loaded.pending {
                    _ = try pairingStore.remove(revision: pending.revision, clearPending: true)
                }
                currentPeer = nil
                runner.sendSync(.credential(active: nil))
                pairingController.loadInitialCredential()
                return ["ok": true]
            } catch {
                return ["ok": false, "error": "clear failed"]
            }

        case "set_drop_revoked_bye":
            let drop = (request["drop"] as? Bool) ?? false
            runner.performOnRunnerSync {
                self.runner.debugDropInboundRevokedBye = drop
            }
            return ["ok": true, "drop": drop]

        case "hold_permission":
            let hold = (request["hold"] as? Bool) ?? false
            let debugStateRef = self.debugState
            let currentSettings = self.settings
            let activeRev = self.currentPeer?.revision
            if hold {
                runner.performOnRunnerSync {
                    // Reset machine permission to undetermined so next Start emits .requestPermission
                    self.runner.machine = SenderMachine()
                    _ = self.runner.machine.step(.settings(currentSettings), nowMs: self.runner.clock.nowMs(), newID: UUID.init)
                    if let activeRev {
                        _ = self.runner.machine.step(.credential(active: activeRev), nowMs: self.runner.clock.nowMs(), newID: UUID.init)
                    }
                    _ = self.runner.machine.step(.foreground(true), nowMs: self.runner.clock.nowMs(), newID: UUID.init)
                    self.runner.debugPermissionRequesterOverride = {
                        await withCheckedContinuation { cont in
                            debugStateRef.pendingPermissionContinuation.withLock { $0 = cont }
                        }
                    }
                }
                return ["ok": true, "holding": true]
            } else {
                let granted = (request["granted"] as? Bool) ?? true
                runner.performOnRunnerSync {
                    self.runner.debugPermissionRequesterOverride = nil
                }
                let cont = debugStateRef.pendingPermissionContinuation.withLock { c -> CheckedContinuation<Bool, Never>? in
                    let v = c; c = nil; return v
                }
                cont?.resume(returning: granted)
                return ["ok": true, "holding": false, "granted": granted]
            }

        case "diagnostics":
            let diag = runner.diagnosticsSnapshot()
            return [
                "ok": true,
                "text": diag.exportText(),
                "stateTransitions": diag.stateTransitionCount,
                "connectSteps": diag.connectStepCount,
                "txPackets": diag.txAudioPackets,
                "macRxPackets": diag.macReportedRxPackets,
                "runningCaptureUnits": diag.runningCaptureUnits,
                "maxRunningCaptureUnits": diag.maxRunningCaptureUnits,
            ]

        case "pair":
            guard let endpoint = request["endpoint"] as? String,
                  let code = request["code"] as? String
            else {
                return ["ok": false, "error": "missing endpoint or code"]
            }
            openPairing()
            submitEntry(address: endpoint, code: code)
            if case .confirmingDestination(let ep, _) = pairingModel.step {
                confirmDestination(ep)
                return ["ok": true, "endpoint": ep.canonicalString]
            }
            return ["ok": false, "error": "validation failed", "step": pairingModel.step.caseName]

        case "close_pairing":
            closePairing()
            return ["ok": true]

        case "start":
            let appState = UIApplication.shared.applicationState.rawValue
            start()
            return ["ok": true, "hostNs": DebugHostClock.nowNs(), "uiApplicationState": appState]

        case "stop":
            stop()
            return ["ok": true, "hostNs": DebugHostClock.nowNs()]

        case "toggle_start_stop":
            if model.wanted { stop() } else { start() }
            return ["ok": true, "wanted": !model.wanted]

        case "mute":
            if let explicit = request["muted"] as? Bool {
                setMute(explicit, origin: .appButton)
                return ["ok": true, "muted": explicit]
            } else {
                let target = !model.muted
                setMute(target, origin: .appButton)
                return ["ok": true, "muted": target]
            }

        case "toggle_mute":
            let count = max(1, min(10, (request["count"] as? Int) ?? 1))
            let startMuted = model.muted
            var nextTarget = !startMuted
            for _ in 0..<count {
                setMute(nextTarget, origin: .appButton)
                nextTarget.toggle()
            }
            return ["ok": true, "toggledCount": count, "uiSnapshotMutedAtTap": startMuted]

        case "set_snapshot_delay":
            let ms = UInt64(max(0, (request["delayMs"] as? Int) ?? 0))
            debugState.snapshotDeliveryDelayMs.withLock { $0 = ms }
            return ["ok": true, "delayMs": ms]

        case "remove_mac":
            removePairedMac()
            return ["ok": true]

        case "blackout":
            let active = (request["active"] as? Bool) ?? false
            let severOldLinks = (request["severOldLinks"] as? Bool) ?? true
            debugState.blackoutGate.setActive(active)
            runner.setDebugBlackout(active: active, severOldLinks: severOldLinks)
            return ["ok": true, "active": active, "severOldLinks": severOldLinks]

        case "drop_inbound_health":
            let active = (request["active"] as? Bool) ?? false
            let droppedLinkID: UUID? = runner.performOnRunnerSync {
                if active {
                    if let activeID = self.runner.machine.state.active?.id {
                        self.runner.debugDropInboundHealthLinks.insert(activeID)
                        return activeID
                    }
                    return nil
                } else {
                    self.runner.debugDropInboundHealthLinks.removeAll()
                    return nil
                }
            }
            return ["ok": true, "active": active, "linkID": droppedLinkID?.uuidString as Any]

        case "jitter_hook":
            #if targetEnvironment(simulator)
            let burstBlocks = (request["burstBlocks"] as? Int) ?? 0
            MicrophoneCapture.setSimulatorJitterBurstBlocks(burstBlocks)
            return ["ok": true, "burstBlocks": MicrophoneCapture.simulatorJitterBurstBlocks]
            #else
            return ["ok": false, "error": "simulator only"]
            #endif

        case "floating_state":
            return floatingStateDictionary()

        case "floating_enable":
            let enabled = (request["enabled"] as? Bool) ?? true
            floatingControlEnabled = enabled
            if !enabled {
                debugState.debugPiPController = nil
                debugState.debugPiPDisplayLayer = nil
            }
            return floatingStateDictionary()

        case "floating_open":
            guard floatingControlEnabled, let floating = floatingControl else {
                return ["ok": false, "error": "floating control not enabled"]
            }
            let useDelegateFallback = (request["delegateFallback"] as? Bool) ?? false
            if !useDelegateFallback {
                openFloatingWindow()
                var d = floatingStateDictionary()
                d["openMode"] = floating.isWindowOpen ? "real_pip" : "real_open_requested"
                return d
            }
            guard floating.isPictureInPictureSupported else {
                return ["ok": false, "error": "picture in picture not supported"]
            }
            let pip = debugOrCreatePiPController(for: floating)
            if !floating.isWindowOpen {
                floating.noteUserInitiatedPiPStartForTesting()
                floating.pictureInPictureControllerWillStartPictureInPicture(pip)
                floating.pictureInPictureControllerDidStartPictureInPicture(pip)
            }
            var d = floatingStateDictionary()
            d["openMode"] = "delegate_fallback"
            return d

        case "floating_set_playing":
            guard floatingControlEnabled, let floating = floatingControl else {
                return ["ok": false, "error": "floating control not enabled"]
            }
            guard let playing = request["playing"] as? Bool else {
                return ["ok": false, "error": "missing playing bool"]
            }
            guard floating.isPictureInPictureSupported else {
                return ["ok": false, "error": "picture in picture not supported"]
            }
            let pip = debugOrCreatePiPController(for: floating)
            floating.pictureInPictureController(pip, setPlaying: playing)
            var d = floatingStateDictionary()
            d["requestedPlaying"] = playing
            return d

        case "floating_close":
            if let floating = floatingControl {
                closeFloatingWindow()
                if floating.isWindowOpen, let pip = debugState.debugPiPController {
                    floating.pictureInPictureControllerWillStopPictureInPicture(pip)
                    floating.pictureInPictureControllerDidStopPictureInPicture(pip)
                }
            }
            return floatingStateDictionary()

        case "ui":
            let screen = request["screen"] as? String ?? "main"
            switch screen {
            case "main":
                isPairingPresented = false
                isDiagnosticsPresented = false
                isCaptureDiagnosticsPresented = false
            case "pairing":
                isDiagnosticsPresented = false
                isCaptureDiagnosticsPresented = false
                openPairing()
            case "diagnostics":
                isPairingPresented = false
                isCaptureDiagnosticsPresented = false
                openDiagnostics()
            case "capture_diagnostics":
                isPairingPresented = false
                isDiagnosticsPresented = false
                isCaptureDiagnosticsPresented = true
            default:
                return ["ok": false, "error": "unknown screen \(screen)"]
            }
            return ["ok": true, "screen": screen]

        case "live_activity_state":
            let m = liveActivityManager
            let activities = Activity<MicLinkActivityAttributes>.activities
            return [
                "ok": true,
                "areActivitiesEnabled": ActivityAuthorizationInfo().areActivitiesEnabled,
                "currentActivityID": m.currentActivityID as Any,
                "currentSessionID": m.currentSessionID?.uuidString as Any,
                "currentEpoch": m.currentEpoch as Any,
                "isAppForeground": m.isAppForeground,
                "waveformUpdateIntervalMs": m.waveformUpdateIntervalMs,
                "activityWaveformUpdateCount": m.activityWaveformUpdateCount,
                "activityUpdateCount": m.activityUpdateCount,
                "waveformBudgetExhausted": m.waveformBudgetExhausted,
                "existingActivitiesCount": activities.count,
                "existingActivityIDs": activities.map(\.id),
                "encodedJSONByteCount": m.lastPushedState?.encodedJSONByteCount as Any,
                "lastMicState": m.lastPushedState?.micState.rawValue as Any,
                "lastIsMuted": m.lastPushedState?.isMuted as Any,
                "lastMuteOrder": m.lastPushedState?.muteOrder as Any,
                "lastShowFloatingWindowButton": m.lastPushedState?.showFloatingWindowButton as Any,
                "lastIsCapturePaused": m.lastPushedState?.isCapturePaused as Any,
                "lastIsUnmuteDisabled": m.lastPushedState?.isUnmuteDisabled as Any,
                "lastUseElapsedTimer": m.lastPushedState?.useElapsedTimer as Any,
                "lastStatusTitle": m.lastPushedState?.statusTitle as Any,
                "lastConnectionStatus": m.lastPushedState?.connectionStatus as Any,
                "lastLevelBars": m.lastPushedState?.levelBars.map(Int.init) as Any,
                "currentStaleDateUnix": m.currentStaleDate?.timeIntervalSince1970 as Any,
                "startCount": m.metrics.startCount,
                "renewCount": m.metrics.renewCount,
                "endCount": m.metrics.endCount,
                "leftoverEndCount": m.metrics.leftoverEndCount,
                "updateAttemptCount": m.metrics.updateAttemptCount,
                "updateCompletedCount": m.metrics.updateCompletedCount,
                "updateSkippedUnchangedCount": m.metrics.updateSkippedUnchangedCount,
                "updateDeferredByReserveCount": m.metrics.updateDeferredByReserveCount,
                "waveformUpdateCountTotal": m.metrics.waveformUpdateCountTotal,
                "waveformBudgetExhaustedCount": m.metrics.waveformBudgetExhaustedCount,
                "freshnessRenewalCount": m.metrics.freshnessRenewalCount,
                "intentAcceptedCount": m.metrics.intentAcceptedCount,
                "intentRejectedCount": m.metrics.intentRejectedCount,
                "lastStartError": m.metrics.lastStartErrorDescription as Any,
                "pendingFloatingWindowOpen": pendingFloatingWindowOpen,
                "pendingFloatingWindowEpoch": floatingWindowCoordinator.pendingRequest?.epoch as Any,
                "floatingControlEnabled": floatingControlEnabled,
                "isFloatingWindowButtonAvailable": isFloatingWindowButtonAvailable,
                "appState": "\(UIApplication.shared.applicationState.rawValue)",
            ]

        case "live_activity_simulate_sending_link":
            let active = (request["active"] as? Bool) ?? false
            debugState.simulateSendingLinkForSoak.withLock { $0 = active }
            let snap = runner.currentSnapshot()
            applyRunnerSnapshot(snap)
            await liveActivityManager.flushPendingOperations()
            return [
                "ok": true,
                "active": active,
                "currentActivityID": liveActivityManager.currentActivityID as Any,
                "lastMicState": liveActivityManager.lastPushedState?.micState.rawValue as Any,
            ]

        case "live_activity_set_rate":
            let intervalMs = UInt64(max(50, min(5_000, (request["intervalMs"] as? Int) ?? 250)))
            liveActivityManager.waveformUpdateIntervalMs = intervalMs
            return ["ok": true, "intervalMs": liveActivityManager.waveformUpdateIntervalMs]

        case "live_activity_tone_envelope":
            let rawMode = (request["mode"] as? String) ?? "off"
            guard let mode = DebugToneEnvelopeMode(rawValue: rawMode) else {
                return ["ok": false, "error": "unknown envelope mode \(rawMode)"]
            }
            let fixed = Float((request["dbfs"] as? Double) ?? -20.0)
            debugState.toneEnvelope.withLock { cfg in
                cfg.mode = mode
                cfg.fixedDBFS = fixed
                cfg.startedHostNs = DebugHostClock.nowNs()
            }
            return ["ok": true, "mode": mode.rawValue, "dbfs": fixed]

        case "live_activity_seed_local_peer":
            guard Self.debugKeychainServiceOverride() != nil else {
                return ["ok": false, "error": "refused without MICLINK_DEBUG_KEYCHAIN_SERVICE"]
            }
            guard let peerID = DeviceID(bytes: Array(1...16)),
                  let record = PeerRecord(
                      id: peerID,
                      revision: SenderStateCatalog.pairedMacRevision,
                      name: (request["name"] as? String) ?? "Mac Studio",
                      key: Data(repeating: 0x42, count: 32),
                      endpoint: "100.100.42.8:47611"
                  )
            else {
                return ["ok": false, "error": "peer build failed"]
            }
            do {
                try pairingStore.replaceLocal(record)
                currentPeer = record
                runner.sendSync(.credential(active: record.revision))
                rebuildModel()
                return ["ok": true, "revision": record.revision.uuidString, "name": record.name]
            } catch {
                return ["ok": false, "error": "store replace failed"]
            }

        case "live_activity_preview_state":
            let preset = (request["preset"] as? String) ?? "live-silent"
            let showFloating = (request["showFloatingWindowButton"] as? Bool) ?? false
            let now = Date()
            let sampleStart = now.addingTimeInterval(-325)
            var customStaleDate: Date? = nil
            let state: MicLinkActivityAttributes.ContentState
            switch preset {
            case "live-silent":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.connectedSending,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "live-speaking":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.connectedSending,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: [3, 7, 10, 6, 9, 4],
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "live-timer":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.connectedSending,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: true,
                    sessionStartedAt: sampleStart
                )
            case "muted":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.connectedMuted,
                    confirmedCaptureMuted: true,
                    muteOrder: 1,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "muted-recovering":
                let mutedRecoveringModel = iPadSenderModel(
                    pairedMac: SenderStateCatalog.pairedMac,
                    wanted: true,
                    muted: true,
                    everConnected: true,
                    capture: .running,
                    connectionPhase: .recovering,
                    recoveryReason: .connectionDropped
                )
                state = LiveActivityManager.makeContentState(
                    from: mutedRecoveringModel,
                    confirmedCaptureMuted: true,
                    muteOrder: 1,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "muted-paused":
                let mutedPausedModel = iPadSenderModel(
                    pairedMac: SenderStateCatalog.pairedMac,
                    wanted: true,
                    muted: true,
                    everConnected: true,
                    capture: .interrupted("a phone call"),
                    connectionPhase: .connected,
                    activeLink: SenderStateCatalog.healthyLink
                )
                state = LiveActivityManager.makeContentState(
                    from: mutedPausedModel,
                    confirmedCaptureMuted: true,
                    muteOrder: 1,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "paused":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.captureInterrupted,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "paused-unknown":
                let unknownInterruptedModel = iPadSenderModel(
                    pairedMac: SenderStateCatalog.pairedMac,
                    wanted: true,
                    everConnected: true,
                    capture: .interrupted(""),
                    connectionPhase: .connected,
                    activeLink: SenderStateCatalog.healthyLink
                )
                state = LiveActivityManager.makeContentState(
                    from: unknownInterruptedModel,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "connecting", "not-connected":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.connecting,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "recovering", "reconnecting":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.recoveryConnectionDropped,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "waiting-for-mac":
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.connectedAwaitingAudioReport,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "stale-unavailable":
                customStaleDate = now.addingTimeInterval(-60)
                state = LiveActivityManager.makeContentState(
                    from: SenderStateCatalog.connectedSending,
                    confirmedCaptureMuted: false,
                    showFloatingWindowButton: showFloating,
                    levelBars: [4, 8, 10, 7, 9, 5],
                    useElapsedTimer: false,
                    sessionStartedAt: sampleStart
                )
            case "ended-neutral":
                state = MicLinkActivityAttributes.ContentState.unavailableFinal(sessionStartedAt: sampleStart)
            default:
                return ["ok": false, "error": "unknown preset \(preset)"]
            }
            liveActivityManager.debugApplyPreviewState(state, customStaleDate: customStaleDate)
            await liveActivityManager.flushPendingOperations()
            return [
                "ok": true,
                "preset": preset,
                "activityID": liveActivityManager.currentActivityID as Any,
                "sessionID": liveActivityManager.currentSessionID?.uuidString as Any,
                "encodedJSONByteCount": state.encodedJSONByteCount,
                "micState": state.micState.rawValue,
                "useElapsedTimer": state.useElapsedTimer,
            ]

        case "live_activity_clear_preview":
            liveActivityManager.debugClearPreviewOverride()
            await liveActivityManager.flushPendingOperations()
            return ["ok": true]

        case "live_activity_trigger_mute_intent":
            let sessionString = (request["sessionID"] as? String)
                ?? liveActivityManager.currentSessionID?.uuidString
                ?? ""
            let desiredMuted = (request["desiredMuted"] as? Bool) ?? true
            let explicitMuteOrder: UInt64?
            if let num = request["expectedMuteOrder"] as? UInt64 {
                explicitMuteOrder = num
            } else if let num = request["expectedMuteOrder"] as? Int, num >= 0 {
                explicitMuteOrder = UInt64(num)
            } else if !desiredMuted {
                explicitMuteOrder = liveActivityManager.lastPushedState?.muteOrder
            } else {
                explicitMuteOrder = nil
            }
            guard let uuid = UUID(uuidString: sessionString) else {
                return ["ok": false, "error": "invalid sessionID"]
            }
            let intent = SetMuteLiveActivityIntent(
                sessionID: uuid,
                desiredMuted: desiredMuted,
                expectedMuteOrder: explicitMuteOrder
            )
            _ = try? await intent.perform()
            return [
                "ok": true,
                "acceptedCount": liveActivityManager.metrics.intentAcceptedCount,
                "rejectedCount": liveActivityManager.metrics.intentRejectedCount,
            ]

        case "live_activity_trigger_floating_intent":
            let sessionString = (request["sessionID"] as? String)
                ?? liveActivityManager.currentSessionID?.uuidString
                ?? ""
            guard let uuid = UUID(uuidString: sessionString) else {
                return ["ok": false, "error": "invalid sessionID"]
            }
            let intent = OpenFloatingWindowLiveActivityIntent(sessionID: uuid)
            _ = try? await intent.perform()
            return [
                "ok": true,
                "pendingFloatingWindowOpen": pendingFloatingWindowOpen,
                "acceptedCount": liveActivityManager.metrics.intentAcceptedCount,
                "rejectedCount": liveActivityManager.metrics.intentRejectedCount,
            ]

        case "floating_control_set_enabled":
            let enabled = (request["enabled"] as? Bool) ?? false
            floatingControlEnabled = enabled
            await liveActivityManager.flushPendingOperations()
            return [
                "ok": true,
                "floatingControlEnabled": floatingControlEnabled,
                "isFloatingWindowButtonAvailable": isFloatingWindowButtonAvailable,
                "isSupported": floatingControlDriver?.isPictureInPictureSupported ?? false,
                "isPossible": floatingControlDriver?.isPictureInPicturePossible ?? false,
                "isWindowOpen": floatingControlDriver?.isWindowOpen ?? false,
                "windowStatus": "\(floatingControlDriver?.windowStatus ?? .disabled)",
            ]

        case "floating_control_status":
            let ctrl = floatingControl
            return [
                "ok": true,
                "floatingControlEnabled": floatingControlEnabled,
                "isFloatingWindowButtonAvailable": isFloatingWindowButtonAvailable,
                "hasController": ctrl != nil,
                "hasAVKitPiPController": ctrl?.pipControllerForTesting != nil,
                "isSupported": ctrl?.isPictureInPictureSupported ?? false,
                "isPossible": ctrl?.isPictureInPicturePossible ?? false,
                "isWindowOpen": ctrl?.isWindowOpen ?? false,
                "windowStatus": "\(ctrl?.windowStatus ?? .disabled)",
                "pendingFloatingWindowOpen": pendingFloatingWindowOpen,
                "callbackCount": floatingCallbackLog.count,
                "callbacks": floatingCallbackLog.suffix(12).map { rec in
                    ["kind": rec.kind, "action": rec.action]
                },
            ]

        case "pip_background_trial_setup":
            let harness = debugState.pipTrialHarness ?? DebugPiPTrialHarness()
            debugState.pipTrialHarness = harness
            floatingWindowController = harness
            LiveActivityIntentBridge.shared.registerDebugBackgroundPiPTrial { [weak harness] in
                await MainActor.run {
                    _ = harness?.requestOpenFloatingWindow()
                }
            }
            return harness.attachToKeyWindow()

        case "pip_background_trial_attempt":
            let intent = DebugBackgroundPiPTrialIntent()
            _ = try? await intent.perform()
            try? await Task.sleep(for: .milliseconds(800))
            return debugState.pipTrialHarness?.statusDictionary() ?? ["ok": false, "error": "not set up"]

        case "pip_background_trial_status":
            return debugState.pipTrialHarness?.statusDictionary() ?? ["ok": false, "error": "not set up"]

        case "pip_background_trial_teardown":
            debugState.pipTrialHarness?.stopAndDetach()
            debugState.pipTrialHarness = nil
            floatingWindowController = nil
            LiveActivityIntentBridge.shared.registerDebugBackgroundPiPTrial(nil)
            return ["ok": true]

        default:
            return ["ok": false, "error": "unknown cmd \(cmd)"]
        }
    }

    private func debugOrCreatePiPController(for floating: FloatingControlController) -> AVPictureInPictureController {
        if let existing = debugState.debugPiPController {
            return existing
        }
        let layer = AVSampleBufferDisplayLayer()
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: floating
        )
        let ctrl = AVPictureInPictureController(contentSource: contentSource)
        debugState.debugPiPDisplayLayer = layer
        debugState.debugPiPController = ctrl
        return ctrl
    }

    private func floatingStateDictionary() -> [String: Any] {
        let fc = floatingControl
        return [
            "ok": true,
            "enabled": floatingControlEnabled,
            "hasController": fc != nil,
            "isSupported": fc?.isPictureInPictureSupported ?? AVPictureInPictureController.isPictureInPictureSupported(),
            "isPossible": fc?.isPictureInPicturePossible ?? false,
            "windowStatus": fc.map { "\($0.windowStatus)" } ?? "disabled",
            "isWindowOpen": fc?.isWindowOpen ?? false,
            "displayState": fc?.displayState.label ?? "OFF",
            "isPlaybackPaused": fc?.isPlaybackPaused ?? true,
            "playEligibility": fc.map { "\($0.playEligibility)" } ?? "refusedWindowClosed",
            "requiresTwoTapUnmute": fc?.requiresTwoTapUnmute ?? false,
            "renderedFrameCount": fc?.renderedFrameCount ?? 0,
            "callbackCount": floatingCallbackLog.count,
            "lastCallback": floatingCallbackLog.last.map { "\($0.kind): \($0.action)" } as Any,
            "muted": model.muted,
            "captureMuted": capture.muted,
        ]
    }
}
#endif
