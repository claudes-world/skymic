// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import AppKit
import Darwin
import Foundation
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import MicOutput
import os
import SwiftUI

// MARK: - DEBUG-Only Self-Peer Identity, Timing/RTT Probes & Automation Control Bridge
// Excluded from Release builds as a whole file in `project.yml`.

struct DebugSelfPeerIdentityProvider: TailscaleIdentityProvider {
    let inner: any TailscaleIdentityProvider
    let allowSelfPeer: Bool

    func currentIdentity() async throws -> TailscaleIdentity {
        let base = try await inner.currentIdentity()
        guard allowSelfPeer else { return base }
        var peers = base.peerAddresses
        peers.insert(base.selfAddress)
        return TailscaleIdentity(selfAddress: base.selfAddress, peerAddresses: peers) ?? base
    }
}

final class MacDebugState: @unchecked Sendable {
    static let quitHookMarkerPrefix = "[MICLINK_DEBUG_QUIT_HOOK_ENTERED] target="

    let outputProbe = DebugOutputAudioProbe()
    let quitBlockTarget = OSAllocatedUnfairLock<String?>(initialState: nil)
    let enteredQuitBlockTargets = OSAllocatedUnfairLock<[String]>(initialState: [])
    var server: DebugUnixControlServer?

    func recordQuitHookEntered(_ target: String, fd: Int32 = STDERR_FILENO) {
        enteredQuitBlockTargets.withLock { $0.append(target) }
        let line = "\(Self.quitHookMarkerPrefix)\(target)\n"
        line.withCString { ptr in
            var remaining = strlen(ptr)
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, ptr.advanced(by: offset), remaining)
                if written <= 0 { break }
                offset += written
                remaining -= written
            }
        }
    }

    func stop() {
        outputProbe.chirpDetector.disableAsync()
        server?.stop()
        server = nil
    }
}

extension ReceiverEffectRunner {
    public func setDebugBlackout(active: Bool, severOldLinks: Bool) {
        performOnRunnerSync {
            let nowMs = self.clock.nowMs()
            if active {
                for id in self.links.keys {
                    self.debugSeveredLinks.insert(id)
                }
                self.diagnostics.record(
                    monotonicMs: nowMs,
                    category: "blackout",
                    detail: "start severed=\(self.debugSeveredLinks.count)"
                )
            } else {
                if !severOldLinks {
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

    func markDebugRevokeRequested() {
        performOnRunnerSync {
            self.debugRevokeTiming = ReceiverRevokeTimingSnapshot()
            self.debugRevokeTiming.lastRevokeRequestedHostNs = DebugHostClock.nowNs()
        }
    }

    func markDebugRoutePullInstalled(for adapter: PlayoutDeviceAdapter?, routeGeneration: UInt64, installedHostNs: UInt64) {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            guard let adapter else {
                self.debugRevokeTiming.lastRouteDetachedHostNs = installedHostNs
                return
            }
            for (linkID, entry) in self.links {
                if let prod = entry.rtcLink as? ProductionReceiverRTCLink,
                   prod.link.playoutAdapter === adapter
                {
                    if var t = self.debugStageTimingsByLink[linkID] {
                        if t.routeInstalledHostNs == nil {
                            t.routeInstalledHostNs = installedHostNs
                        }
                        t.routeGeneration = routeGeneration
                        if self.currentOutputRunning && t.outputRunningHostNs == nil {
                            t.outputAlreadyRunningAtRoute = true
                        }
                        self.debugStageTimingsByLink[linkID] = t
                    }
                    break
                }
            }
        }
    }

    func debugStageTimingsSnapshot(probe: DebugOutputAudioProbe) -> (active: [ReceiverStageTimingSnapshot], recent: [ReceiverStageTimingSnapshot], revoke: ReceiverRevokeTimingSnapshot) {
        performOnRunnerSync {
            let activeList = self.debugStageTimingsByLink.values.map { t -> ReceiverStageTimingSnapshot in
                var copy = t
                // Attribute first non-silent sound STRICTLY via the link's own installed routeGeneration!
                if copy.firstNonSilentPullHostNs == nil, let gen = copy.routeGeneration {
                    copy.firstNonSilentPullHostNs = probe.firstNonSilentHostNs(forRouteGeneration: gen)
                }
                return copy
            }
            let recentList = self.debugRecentStageTimings.map { t -> ReceiverStageTimingSnapshot in
                var copy = t
                if copy.firstNonSilentPullHostNs == nil, let gen = copy.routeGeneration {
                    copy.firstNonSilentPullHostNs = probe.firstNonSilentHostNs(forRouteGeneration: gen)
                }
                return copy
            }
            return (activeList, recentList, self.debugRevokeTiming)
        }
    }

    func debugActiveLinkAuthSnapshot() -> (verified: Bool, gateOpen: Bool) {
        performOnRunnerSync {
            guard let id = self.machine.state.active?.id ?? self.machine.state.staged?.id,
                  let prod = self.links[id]?.rtcLink as? ProductionReceiverRTCLink else {
                return (false, false)
            }
            return (prod.link.isBoundaryVerified, prod.link.isAudioGateOpen)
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

extension MacAppComposer {
    static func debugKeychainServiceOverride() -> String? {
        guard let svc = ProcessInfo.processInfo.environment["MICLINK_DEBUG_KEYCHAIN_SERVICE"],
              !svc.isEmpty
        else {
            return nil
        }
        return svc
    }

    static func makeDebugIdentityProvider(base: any TailscaleIdentityProvider) -> any TailscaleIdentityProvider {
        let allowSelfPeer = ProcessInfo.processInfo.environment["MICLINK_ALLOW_SELF_PEER"] == "1"
        return DebugSelfPeerIdentityProvider(inner: base, allowSelfPeer: allowSelfPeer)
    }

    func wireDebugPlayoutInstallObserver() {
        let runnerRef = self.runner
        let analyzedRef = self.analyzedOutput
        playoutRouter.debugOnPullInstalled = { adapter, _ in
            let installedHostNs = DebugHostClock.nowNs()
            let gen: UInt64
            if adapter != nil {
                gen = analyzedRef.advanceRouteGeneration()
            } else {
                analyzedRef.clearRouteGeneration()
                gen = 0
            }
            runnerRef.markDebugRoutePullInstalled(for: adapter, routeGeneration: gen, installedHostNs: installedHostNs)
        }
    }

    func startDebugControlServerIfConfigured() {
        guard let sockPath = ProcessInfo.processInfo.environment["MICLINK_DEBUG_CTL_SOCK"],
              !sockPath.isEmpty
        else {
            return
        }
        let server = DebugUnixControlServer(socketPath: sockPath, queueLabel: "do.claude.skymic.mac.debugctl") { [weak self] requestData in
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

    private func handleDebugCommand(_ request: [String: Any]) async -> [String: Any] {
        let cmd = request["cmd"] as? String ?? ""
        switch cmd {
        case "ping":
            return ["ok": true, "hostNs": DebugHostClock.nowNs()]

        case "state":
            let snap = runner.currentSnapshot()
            applyRunnerSnapshot(snap)
            let analysis = sampleAnalyzer.snapshot()
            let probe = debugState.outputProbe
            let pitchHz: Double? = analysis.isReceivingNonSilentAudio
                ? probe.computeDominantPitchHz(sampleRate: analysis.sampleRateHz)
                : nil
            let diag = runner.diagnosticsSnapshot()
            let st = snap.machine.state
            let bhMetrics = blackHoleOutput.metricsSnapshot()
            let bhCounters = BlackHoleOutput.resourceCounters()
            let routerCounters = PlayoutRouter.resourceCounters()
            let activeLinkAuth = runner.debugActiveLinkAuthSnapshot()
            let timings = runner.debugStageTimingsSnapshot(probe: probe)
            return [
                "ok": true,
                "monotonicMs": snap.nowMs,
                "hostNs": DebugHostClock.nowNs(),
                "asleep": st.asleep,
                "listener": "\(st.listener)",
                "listenerEndpoint": model.listenerEndpointText as Any,
                "output": "\(st.output)",
                "boundDeviceUID": bhMetrics.boundDeviceUID as Any,
                "deviceSampleRate": bhMetrics.deviceSampleRate,
                "bhLongestGapMs": bhMetrics.longestGapSeconds * 1000.0,
                "bhLongestCallbackDurMs": bhMetrics.longestCallbackDurationSeconds * 1000.0,
                "bhRenderErrors": bhMetrics.renderErrorCount,
                "bhInstalledPulls": bhCounters.installedPulls,
                "bhMaxInstalledPulls": bhCounters.maxInstalledPulls,
                "bhRunningOutputUnits": bhCounters.runningOutputUnits,
                "bhMaxRunningOutputUnits": bhCounters.maxRunningOutputUnits,
                "bhRunningCoreAudioUnits": bhCounters.runningCoreAudioUnits,
                "bhMaxRunningCoreAudioUnits": bhCounters.maxRunningCoreAudioUnits,
                "bhActivePullInvocations": bhCounters.activePullInvocations,
                "bhMaxActivePullInvocations": bhCounters.maxActivePullInvocations,
                "routerInstalledPulls": routerCounters.installedBindings,
                "routerMaxInstalledPulls": routerCounters.maxInstalledBindings,
                "routerActiveDeviceRenderLeases": routerCounters.activeRoutes,
                "routerMaxActiveDeviceRenderLeases": routerCounters.maxActiveRoutes,
                "routerConcurrentDevicePulls": routerCounters.concurrentDevicePulls,
                "routerMaxConcurrentDevicePulls": routerCounters.maxConcurrentDevicePulls,
                "playoutHealthState": "\(playoutRouter.healthState)",
                "playoutCallerTimeouts": playoutRouter.debugCallerTimeoutCount,
                "playoutWorkerProgress": playoutRouter.debugWorkerProgressCount,
                "playoutOutputAttached": playoutRouter.debugIsOutputAttached,
                "playoutPhysicalRunning": playoutRouter.isOutputRunning,
                "playoutRoutedConsumerID": playoutRouter.debugRoutedConsumerID,
                "playoutRoutedVerified": playoutRouter.debugRoutedVerified,
                "playoutRoutedAuthorized": playoutRouter.debugRoutedAuthorized,
                "playoutLastPopNs": playoutRouter.debugPlayoutLastPopNs,
                "activeLinkVerified": activeLinkAuth.verified,
                "activeLinkGateOpen": activeLinkAuth.gateOpen,
                "connectionTitle": model.connectionStateTitle,
                "statusBadge": model.statusBadgeText,
                "controlDelayed": snap.machine.isControlDelayed,
                "pairedDeviceName": pairedDeviceSummary?.name as Any,
                "pairedDeviceRevision": pairedDeviceSummary?.revision.uuidString as Any,
                "activeLinkID": st.active?.id.uuidString as Any,
                "activePhase": st.active.map { $0.phase.descriptionForDiag } as Any,
                "stagedLinkID": st.staged?.id.uuidString as Any,
                "stagedPhase": st.staged.map { $0.phase.descriptionForDiag } as Any,
                "routedLinkID": snap.machine.routedLinkID?.uuidString as Any,
                "activeRouteCount": routerCounters.activeRoutes,
                "maxConcurrentRoutes": routerCounters.maxActiveRoutes,
                "activeOutputCount": bhCounters.runningOutputUnits,
                "maxConcurrentOutputs": bhCounters.maxRunningOutputUnits,
                "rxPackets": st.active?.rx ?? 0,
                "violations": st.violations,
                "microphonePermission": "\(model.microphonePermission)",
                "outputCallbacks": analysis.deviceCallbacks,
                "outputNonSilentCallbacks": analysis.nonSilentCallbacks,
                "outputCallbackFrames": analysis.lastCallbackFrames,
                "outputSampleRateHz": analysis.sampleRateHz,
                "outputLevelDBFS": analysis.levelDBFS,
                "outputLeftDBFS": analysis.leftLevelDBFS,
                "outputRightDBFS": analysis.rightLevelDBFS,
                "outputPitchHz": pitchHz as Any,
                "outputLongestCallbackGapMs": analysis.longestCallbackGapMs,
                "outputLongestNonSilentGapMs": analysis.longestNonSilentGapMs,
                "outputGapsOver100Ms": analysis.gapsOver100Ms,
                "outputFirstNonSilentMs": analysis.firstNonSilentMonotonicMs as Any,
                "outputLastNonSilentMs": analysis.lastNonSilentMonotonicMs as Any,
                "outputFirstNonSilentHostNs": probe.windowFirstNonSilentHostNs as Any,
                "outputLastNonSilentHostNs": probe.windowLastNonSilentHostNs as Any,
                "outputRouteGeneration": analyzedOutput.currentRouteGeneration,
                "outputReceivingNonSilent": analysis.isReceivingNonSilentAudio,
                "diagMaxRoutes": diag.maxObservedConcurrentRoutes,
                "diagMaxOutputs": diag.maxObservedConcurrentOutputs,
                "revokeTiming": timings.revoke.toDictionary(),
            ]

        case "stage_timings":
            let probe = debugState.outputProbe
            let t = runner.debugStageTimingsSnapshot(probe: probe)
            return [
                "ok": true,
                "hostNs": DebugHostClock.nowNs(),
                "outputFirstNonSilentHostNs": probe.windowFirstNonSilentHostNs as Any,
                "outputLastNonSilentHostNs": probe.windowLastNonSilentHostNs as Any,
                "active": t.active.map { $0.toDictionary() },
                "recent": t.recent.map { $0.toDictionary() },
                "revoke": t.revoke.toDictionary(),
            ]

        case "rtt_stats":
            let nowHost = DebugHostClock.nowNs()
            let (linkID, stats, rttIsOld, pairResponseAgeMs) = runner.debugActiveLinkRawStats()
            let analysis = sampleAnalyzer.snapshot()
            let bhMetrics = blackHoleOutput.metricsSnapshot()
            var d: [String: Any] = [
                "ok": true,
                "hostNs": nowHost,
                "linkID": linkID?.uuidString as Any,
                "rttIsOld": rttIsOld,
                "pairResponseAgeMs": pairResponseAgeMs as Any,
                "deviceSampleRate": bhMetrics.deviceSampleRate,
                "outputCallbackFrames": analysis.lastCallbackFrames,
                "outputBufferMs": bhMetrics.deviceSampleRate > 0 ? (Double(analysis.lastCallbackFrames) * 1000.0 / bhMetrics.deviceSampleRate) : 0.0,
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
                if let pair = s.transport?.selectedPair {
                    d["selectedPairKey"] = "\(pair.localAddress):\(pair.localPort)->\(pair.remoteAddress):\(pair.remotePort)"
                    d["pairTotalRTTMs"] = pair.totalRoundTripTimeMs as Any
                    d["pairResponsesReceived"] = pair.responsesReceived as Any
                    d["pairRequestsSent"] = pair.requestsSent as Any
                    d["pairStatTimestampUs"] = pair.statTimestampUs as Any
                    d["pairState"] = pair.state as Any
                    d["pairNominated"] = pair.nominated
                }
                if let inbound = s.inboundAudio {
                    d["rxPackets"] = inbound.packetsReceived
                    d["packetsLost"] = inbound.packetsLost
                    d["jitterBufferDelaySeconds"] = inbound.jitterBufferDelaySeconds
                    d["jitterBufferEmittedCount"] = inbound.jitterBufferEmittedCount
                    d["jitterBufferAvgDelayMs"] = inbound.averageJitterBufferDelayMs as Any
                    d["jitterBufferTargetDelaySeconds"] = inbound.jitterBufferTargetDelaySeconds
                    d["jitterBufferMinimumDelaySeconds"] = inbound.jitterBufferMinimumDelaySeconds
                    d["concealedSamples"] = inbound.concealedSamples
                    d["totalSamplesReceived"] = inbound.totalSamplesReceived
                }
                if let codec = s.negotiatedCodec {
                    d["codecMimeType"] = codec.mimeType
                    d["codecClockRate"] = codec.clockRate as Any
                    d["codecMeasuredPtimeMs"] = codec.measuredPacketTimeMs as Any
                    d["codecMeasuredBitrateBps"] = codec.measuredBitrateBps as Any
                }
            }
            return d

        case "reset_counters":
            BlackHoleOutput.resetResourceHighWaterMarks()
            PlayoutRouter.resetResourceHighWaterMarks()
            return ["ok": true]

        case "chirp_monitor":
            let action = (request["action"] as? String) ?? "snapshot"
            let detector = debugState.outputProbe.chirpDetector
            switch action {
            case "start":
                detector.startMonitoring()
                return ["ok": true, "running": true, "hostNs": DebugHostClock.nowNs()]
            case "stop":
                // Disable -> stop timer -> drain processQueue BEFORE snapshotting!
                let snap = detector.stopMonitoringAndSnapshot()
                return [
                    "ok": true,
                    "running": false,
                    "hostNs": DebugHostClock.nowNs(),
                    "events": snap.events.map { $0.toDictionary() },
                    "droppedChunks": snap.droppedChunks,
                    "processedSamples": snap.processedSamples,
                    "sampleRate": snap.lastSampleRate,
                    "callbackFrames": snap.lastCallbackFrames,
                ]
            default:
                detector.flushForTesting()
                let snap = detector.snapshot()
                return [
                    "ok": true,
                    "running": detector.isRunning,
                    "hostNs": DebugHostClock.nowNs(),
                    "events": snap.events.map { $0.toDictionary() },
                    "droppedChunks": snap.droppedChunks,
                    "processedSamples": snap.processedSamples,
                    "sampleRate": snap.lastSampleRate,
                    "callbackFrames": snap.lastCallbackFrames,
                ]
            }

        case "open_pairing":
            guard let endpoint = model.listenerEndpointText else {
                return ["ok": false, "error": "listener not active", "listener": "\(lastRunnerSnapshot.machine.state.listener)"]
            }
            do {
                let info = try await pairingCoordinator.openPairingAndWaitForDebug(
                    endpoint: endpoint,
                    replacingDeviceName: pairedDeviceSummary?.name
                )
                if (request["openWindow"] as? Bool) ?? true {
                    openPairingWindowIfRegistered()
                }
                return [
                    "ok": true,
                    "endpoint": endpoint,
                    "code": info.code.formatted,
                    "paste": "\(endpoint) \(info.code.formatted)",
                    "actualWindowVisible": isActualPairingWindowVisible,
                ]
            } catch {
                return ["ok": false, "error": "issue code failed"]
            }

        case "close_pairing":
            closePairing()
            dismissPairingWindow()
            return ["ok": true, "actualWindowVisible": isActualPairingWindowVisible]

        case "pairing_sheet_state":
            let statusName: String
            var hasCode = false
            var succeededDeviceName: String?
            switch pairingSheet.status {
            case .active:
                statusName = "active"
                hasCode = true
            case .pendingConfirmation:
                statusName = "pendingConfirmation"
            case .succeeded(let name):
                statusName = "succeeded"
                succeededDeviceName = name
            case .expired:
                statusName = "expired"
            case .unavailable:
                statusName = "unavailable"
            case .failed:
                statusName = "failed"
            }
            return [
                "ok": true,
                "isSheetVisible": pairingCoordinator.isSheetVisible,
                "actualWindowVisible": isActualPairingWindowVisible,
                "status": statusName,
                "succeededDeviceName": succeededDeviceName as Any,
                "hasActiveCode": hasCode,
                "activeCodeToken": pairingCoordinator.activeCodeToken as Any,
                "hasPasteText": pairingSheet.pasteText != nil,
                "stagedPendingRevision": pairingCoordinator.stagedPendingRevision?.uuidString as Any,
            ]

        case "regenerate_pairing":
            pairingCoordinator.issueNewCode(
                endpoint: model.listenerEndpointText,
                replacingDeviceName: pairedDeviceSummary?.name
            )
            await pairingCoordinator.drainPendingOperations()
            return [
                "ok": true,
                "activeCodeToken": pairingCoordinator.activeCodeToken as Any,
                "code": pairingCoordinator.activeCodeFormatted as Any,
                "endpoint": model.listenerEndpointText as Any,
            ]

        case "sleep":
            handleSystemSleep()
            return ["ok": true, "asleep": true]

        case "wake":
            handleSystemWake()
            return ["ok": true, "asleep": false]

        case "revoke":
            guard let rev = pairedDeviceSummary?.revision else {
                return ["ok": false, "error": "no paired device"]
            }
            runner.markDebugRevokeRequested()
            let reqHostNs = DebugHostClock.nowNs()
            do {
                let outcome = try await executor.revokeDevice(revision: rev)
                await refreshCredentialSummaryAsync()
                return ["ok": true, "outcome": "\(outcome)", "revokeRequestedHostNs": reqHostNs]
            } catch {
                return ["ok": false, "error": "revoke failed: \(error)"]
            }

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
                pairedDeviceSummary = nil
                runner.sendSync(.credential(active: nil))
                return ["ok": true]
            } catch {
                return ["ok": false, "error": "clear failed"]
            }

        case "reset_audio_window":
            sampleAnalyzer.resetContinuityWindow()
            return ["ok": true, "monotonicMs": clock.nowMs(), "hostNs": DebugHostClock.nowNs()]

        case "blackout":
            let active = (request["active"] as? Bool) ?? false
            let severOldLinks = (request["severOldLinks"] as? Bool) ?? true
            runner.setDebugBlackout(active: active, severOldLinks: severOldLinks)
            return ["ok": true, "active": active, "severOldLinks": severOldLinks, "monotonicMs": clock.nowMs()]

        case "diagnostics":
            let diag = runner.diagnosticsSnapshot()
            return [
                "ok": true,
                "text": diag.exportText(),
                "stateTransitions": diag.stateTransitionCount,
                "connectSteps": diag.connectStepCount,
                "rxPackets": diag.rxAudioPackets,
                "maxConcurrentRoutes": diag.maxObservedConcurrentRoutes,
                "maxConcurrentOutputs": diag.maxObservedConcurrentOutputs,
            ]

        case "snapshot_png":
            guard let path = request["path"] as? String, !path.isEmpty else {
                return ["ok": false, "error": "missing path"]
            }
            let allowedDir = ProcessInfo.processInfo.environment["MICLINK_DEBUG_SCREENSHOT_DIR"]
            guard let validatedURL = DebugScreenshotPathValidator.validatedOutputURL(
                requestedPath: path,
                allowedDirectoryPath: allowedDir
            ) else {
                return ["ok": false, "error": "screenshot path rejected (must be inside MICLINK_DEBUG_SCREENSHOT_DIR)"]
            }
            let kind = request["kind"] as? String ?? "popover"
            let snap = runner.currentSnapshot()
            applyRunnerSnapshot(snap)
            let (ok, mode) = captureOrRenderLiveViewPNG(kind: kind, to: validatedURL)
            return ["ok": ok, "path": validatedURL.path, "kind": kind, "captureMode": mode]

        case "inject_quit_block":
            let target = request["target"] as? String
            if let target, !["runner", "output", "listener"].contains(target) {
                return ["ok": false, "error": "unknown quit block target \(target)"]
            }
            debugState.quitBlockTarget.withLock { $0 = target }
            return ["ok": true, "target": target as Any]

        case "request_mute":
            guard let muted = request["muted"] as? Bool else {
                return ["ok": false, "error": "missing muted bool"]
            }
            let reqHostNs = DebugHostClock.nowNs()
            requestMuteFromMac(muted)
            return ["ok": true, "muted": muted, "requestedHostNs": reqHostNs]

        case "toggle_mute":
            let reqHostNs = DebugHostClock.nowNs()
            let explicitReq = floatingIslandController.viewState.model.muteControl.explicitRequest
            requestMuteFromMac(explicitReq)
            return ["ok": true, "desiredMuted": explicitReq.desiredMuted, "requestedHostNs": reqHostNs]

        case "island_state":
            let snap = runner.currentSnapshot()
            applyRunnerSnapshot(snap)
            let ctrl = floatingIslandController!
            let panel = ctrl.panel
            let popoverPanel = menuPopoverController.panel
            let frameDict: [String: Any]? = panel.map { p in
                [
                    "x": Double(p.frame.origin.x),
                    "y": Double(p.frame.origin.y),
                    "width": Double(p.frame.width),
                    "height": Double(p.frame.height),
                ]
            }
            let popoverFrameDict: [String: Any]? = popoverPanel.flatMap { p in
                guard p.isVisible else { return nil }
                return [
                    "x": Double(p.frame.origin.x),
                    "y": Double(p.frame.origin.y),
                    "width": Double(p.frame.width),
                    "height": Double(p.frame.height),
                ]
            }
            let activeMuted = snap.machine.state.active?.muted ?? false
            return [
                "ok": true,
                "hostNs": DebugHostClock.nowNs(),
                "showIsland": ctrl.isEnabled,
                "isPanelVisible": ctrl.isPanelVisible,
                "isExpanded": ctrl.isExpanded,
                "horizontalRatio": ctrl.horizontalRatio,
                "visualState": "\(ctrl.viewState.model.visualState)",
                "statusTitle": ctrl.viewState.model.statusTitle,
                "statusBadge": ctrl.viewState.model.statusBadge,
                "menuBarIconState": model.iconState.rawValue,
                "deviceName": ctrl.viewState.model.deviceName,
                "waveBars": ctrl.viewState.waveBars,
                "waveRedrawCount": ctrl.waveRedrawCount,
                "waveTickCount": ctrl.waveTickCount,
                "activeMuted": activeMuted,
                "activeMuteRevision": snap.machine.state.active?.muteRevision ?? 0,
                "isMuteStateUnknown": model.muteStateUnknown,
                "versionMismatch": model.versionMismatch,
                "canRequestMute": snap.machine.canRequestMute,
                "mutePending": snap.machine.pendingMuteRequest != nil,
                "mutePendingDesired": snap.machine.pendingMuteRequest?.desiredMuted as Any,
                "muteError": snap.machine.lastMuteError?.displayText as Any,
                "panelFrame": frameDict as Any,
                "panelCanBecomeKey": panel?.canBecomeKey ?? false,
                "panelCanBecomeMain": panel?.canBecomeMain ?? false,
                "panelIsKeyWindow": panel?.isKeyWindow ?? false,
                "panelIgnoresMouseEvents": panel?.ignoresMouseEvents ?? false,
                "panelLevel": panel?.level.rawValue ?? 0,
                "isMenuPopoverVisible": menuPopoverController.isVisible,
                "menuPopoverFrame": popoverFrameDict as Any,
                "menuPopoverCanBecomeKey": popoverPanel?.canBecomeKey ?? false,
                "menuPopoverIsKeyWindow": popoverPanel?.isKeyWindow ?? false,
                "appIsActive": NSApplication.shared.isActive,
                "activationPolicy": NSApplication.shared.activationPolicy().rawValue,
            ]

        case "island_set":
            let ctrl = floatingIslandController!
            if let enabled = request["showIsland"] as? Bool {
                setShowIsland(enabled)
            }
            if let expanded = request["expanded"] as? Bool {
                let animated = (request["animated"] as? Bool) ?? false
                ctrl.setExpanded(expanded, animated: animated)
            }
            if let ratio = request["horizontalRatio"] as? Double {
                ctrl.setHorizontalRatio(ratio, persist: true)
            }
            if let action = request["action"] as? String {
                switch action {
                case "toggle_expanded":
                    ctrl.toggleExpanded()
                case "mute_click":
                    let clickHostNs = DebugHostClock.nowNs()
                    ctrl.triggerMuteAction()
                    return ["ok": true, "clickedHostNs": clickHostNs]
                case "open_menu":
                    let opened = openMenuBarPanel()
                    return [
                        "ok": true,
                        "openedMenuBar": opened,
                        "isMenuPopoverVisible": menuPopoverController.isVisible,
                        "appIsActive": NSApplication.shared.isActive,
                    ]
                case "close_menu":
                    closeMenuBarPanel()
                    return ["ok": true, "isMenuPopoverVisible": menuPopoverController.isVisible]
                case "screen_changed":
                    ctrl.handleScreenParametersChanged()
                case "panel_mouse_click":
                    guard let panel = ctrl.panel, panel.isVisible else {
                        return ["ok": false, "error": "island panel not visible"]
                    }
                    let normX = min(max((request["normX"] as? Double) ?? 0.5, 0.05), 0.95)
                    let normY = min(max((request["normY"] as? Double) ?? 0.5, 0.05), 0.95)
                    let bounds = panel.contentView?.bounds ?? CGRect(origin: .zero, size: panel.frame.size)
                    let pt = CGPoint(x: bounds.width * normX, y: bounds.height * normY)
                    let now = ProcessInfo.processInfo.systemUptime
                    let clickHostNs = DebugHostClock.nowNs()
                    if let down = NSEvent.mouseEvent(
                        with: .leftMouseDown,
                        location: pt,
                        modifierFlags: [],
                        timestamp: now,
                        windowNumber: panel.windowNumber,
                        context: nil,
                        eventNumber: 1,
                        clickCount: 1,
                        pressure: 1.0
                    ), let up = NSEvent.mouseEvent(
                        with: .leftMouseUp,
                        location: pt,
                        modifierFlags: [],
                        timestamp: now + 0.02,
                        windowNumber: panel.windowNumber,
                        context: nil,
                        eventNumber: 2,
                        clickCount: 1,
                        pressure: 0.0
                    ) {
                        panel.sendEvent(down)
                        panel.sendEvent(up)
                    }
                    return [
                        "ok": true,
                        "clickedHostNs": clickHostNs,
                        "isExpanded": ctrl.isExpanded,
                        "panelIsKeyWindow": panel.isKeyWindow,
                        "panelCanBecomeKey": panel.canBecomeKey,
                        "appIsActive": NSApplication.shared.isActive,
                    ]
                default:
                    return ["ok": false, "error": "unknown island action \(action)"]
                }
            }
            return [
                "ok": true,
                "isPanelVisible": ctrl.isPanelVisible,
                "isExpanded": ctrl.isExpanded,
                "showIsland": ctrl.isEnabled,
                "horizontalRatio": ctrl.horizontalRatio,
            ]

        case "quit":
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(20))
                self?.quitCleanly()
            }
            return ["ok": true]

        default:
            return ["ok": false, "error": "unknown cmd \(cmd)"]
        }
    }

    /// Constructs an independent masked copy of `sheet` so live pairing codes are NEVER written to disk.
    static func maskedPairingSheet(from sheet: PairingSheetModel) -> PairingSheetModel {
        switch sheet.status {
        case let .active(endpoint, _, remainingSeconds):
            return PairingSheetModel(
                status: .active(endpoint: endpoint, code: "••••-••••-••••", remainingSeconds: remainingSeconds),
                replacingDeviceName: sheet.replacingDeviceName,
                copiedToClipboard: sheet.copiedToClipboard
            )
        default:
            return sheet
        }
    }

    private func maskedPairingSheetForScreenshot() -> PairingSheetModel {
        Self.maskedPairingSheet(from: pairingSheet)
    }

    /// Captures an in-process PNG of the requested surface without Screen Recording permission.
    /// Pairing screenshots ALWAYS render from the independently constructed masked
    /// `PairingSheetModel` and NEVER read pixels from a native `NSWindow` whose SwiftUI tree
    /// could still hold a live pairing code.
    private func captureOrRenderLiveViewPNG(kind: String, to url: URL) -> (Bool, String) {
        if kind == "pairing" {
            return (renderLiveViewPNG(kind: "pairing", to: url), "rendered_masked")
        }
        if kind == "island" {
            if let panel = floatingIslandController.panel, panel.isVisible {
                panel.layoutIfNeeded()
                panel.displayIfNeeded()
                if captureInProcessWindow(panel, to: url) {
                    return (true, "real_island_panel")
                }
            }
            return (renderLiveViewPNG(kind: "island", to: url), "rendered_island")
        }
        if let realWindow = findVisibleRealWindow(for: kind) {
            realWindow.layoutIfNeeded()
            realWindow.displayIfNeeded()
            if captureInProcessWindow(realWindow, to: url) {
                return (true, "real_window")
            }
        }
        return (renderLiveViewPNG(kind: kind, to: url), "rendered")
    }

    private func findVisibleRealWindow(for kind: String) -> NSWindow? {
        // Explicitly exclude pairing windows from native-window capture.
        guard kind != "pairing" else { return nil }
        for win in NSApplication.shared.windows where win.isVisible && win.frame.width > 100 && win.frame.height > 100 {
            if win.title.localizedCaseInsensitiveContains("Pair") {
                continue
            }
            switch kind {
            case "diagnostics":
                if win.title.localizedCaseInsensitiveContains("Diagnostics") { return win }
            case "popover":
                let cls = NSStringFromClass(type(of: win))
                if cls.contains("MenuBarExtra") || cls.contains("Popover") { return win }
            default:
                break
            }
        }
        return nil
    }

    private func captureInProcessWindow(_ window: NSWindow, to url: URL) -> Bool {
        guard let rootView = window.contentView?.superview ?? window.contentView else { return false }
        let bounds = rootView.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = rootView.bitmapImageRepForCachingDisplay(in: bounds)
        else {
            return false
        }
        rootView.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func renderLiveViewPNG(kind: String, to url: URL) -> Bool {
        let content: AnyView
        switch kind {
        case "pairing":
            let masked = maskedPairingSheetForScreenshot()
            content = AnyView(
                SheetPreviewFrame(colorScheme: .light) {
                    PairingSheetView(model: masked)
                }
            )
        case "diagnostics":
            refreshDiagnosticsText()
            let diagText = runner.diagnosticsSnapshot().exportText()
            diagnosticsText = diagText
            content = AnyView(
                SheetPreviewFrame(colorScheme: .light) {
                    ReceiverDiagnosticsView(text: diagText, onRefresh: {}, onClose: {})
                }
            )
        case "island":
            let ctrl = floatingIslandController!
            content = AnyView(
                FloatingIslandPreviewFrame(
                    model: ctrl.viewState.model,
                    isExpanded: ctrl.isExpanded,
                    waveBars: ctrl.viewState.waveBars,
                    backdrop: .dark
                )
            )
        default:
            content = AnyView(
                MenuBarStatePreviewFrame(
                    model: model,
                    colorScheme: .light,
                    actions: MacReceiverActions(onOpenDiagnostics: {})
                )
            )
        }

        var cgImage: CGImage?
        let render = {
            let renderer = ImageRenderer(content: content.environment(\.usesOffscreenControlFallbacks, true))
            renderer.scale = 2.0
            cgImage = renderer.cgImage
        }
        if let appearance = NSAppearance(named: .aqua) {
            appearance.performAsCurrentDrawingAppearance(render)
        } else {
            render()
        }
        guard let cgImage else { return false }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
#endif
