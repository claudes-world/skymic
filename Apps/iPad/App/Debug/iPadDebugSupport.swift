// SPDX-License-Identifier: MIT

#if DEBUG
import AVFoundation
import AVKit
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

final class iPadDebugState: @unchecked Sendable {
    let blackoutGate = DebugBlackoutGate()
    let lastTCPConnectedHostNs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    let snapshotDeliveryDelayMs = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    let pendingPermissionContinuation = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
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
        case let .state(seq, ack, capture, muted):
            echo.lastMachineSeq = max(echo.lastMachineSeq, seq)
            let wireSeq = seq &+ echo.outboundSeqOffset
            echo.wireToMachineSeq.append((wire: wireSeq, machine: seq))
            if echo.wireToMachineSeq.count > 128 {
                echo.wireToMachineSeq.removeFirst(echo.wireToMachineSeq.count - 128)
            }
            return .state(seq: wireSeq, ack: ack, capture: capture, muted: muted)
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
