// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import MicLinkCore
import MicLinkRTC
import os

// MARK: - Memory-Only Receiver Diagnostics (No Secrets, No Audio, Never Written to Disk)

public struct ReceiverDiagnosticsEntry: Equatable, Sendable {
    public let monotonicMs: UInt64
    public let category: String
    public let detail: String
}

public struct ReceiverDiagnosticsSnapshot: Equatable, Sendable {
    public let monotonicMs: UInt64
    public let listenerState: String
    public let outputState: String
    public let activeLinkShortID: String?
    public let activePhase: String
    public let stagedLinkShortID: String?
    public let routedLinkShortID: String?
    public let controlDelayed: Bool
    public let activeRouteCount: Int
    public let maxObservedConcurrentRoutes: Int
    public let activeOutputCount: Int
    public let maxObservedConcurrentOutputs: Int
    public let rxAudioPackets: UInt64
    public let roundTripMs: Double?
    public let roundTripStale: Bool
    public let jitterMs: Double?
    public let packetLossPercent: Double?
    public let negotiatedCodecSummary: String?
    public let outputAnalysis: OutputAudioAnalysis
    public let boundaryViolations: Int
    public let stateTransitionCount: Int
    public let connectStepCount: Int
    public let entries: [ReceiverDiagnosticsEntry]

    public func exportText() -> String {
        var lines: [String] = []
        lines.append("SkyMic Mac Diagnostics (in-memory)")
        lines.append("monotonic_ms: \(monotonicMs)")
        lines.append("listener: \(listenerState)")
        lines.append("output: \(outputState)")
        lines.append("active_link: \(activeLinkShortID ?? "none") phase=\(activePhase) staged_link=\(stagedLinkShortID ?? "none") routed=\(routedLinkShortID ?? "none")")
        lines.append("control_delayed: \(controlDelayed)")
        lines.append("invariants: routes=\(activeRouteCount) max_routes=\(maxObservedConcurrentRoutes) outputs=\(activeOutputCount) max_outputs=\(maxObservedConcurrentOutputs)")
        lines.append("rx_audio_packets: \(rxAudioPackets)")
        let rttStr = roundTripMs.map { String(format: "%.1f%@", $0, roundTripStale ? " (old)" : "") } ?? "n/a"
        lines.append("network: rtt_ms=\(rttStr) jitter_ms=\(jitterMs.map { String(format: "%.1f", $0) } ?? "n/a") loss_pct=\(packetLossPercent.map { String(format: "%.2f", $0) } ?? "n/a")")
        lines.append("codec: \(negotiatedCodecSummary ?? "n/a")")
        lines.append(String(
            format: "blackhole_output: callbacks=%llu non_silent=%llu sr=%.0fHz level=%.1fdBFS (L=%.1f R=%.1f) longest_cb_gap=%.2fms longest_audio_gap=%.2fms gaps_over_100ms=%llu",
            outputAnalysis.deviceCallbacks,
            outputAnalysis.nonSilentCallbacks,
            outputAnalysis.sampleRateHz,
            outputAnalysis.levelDBFS,
            outputAnalysis.leftLevelDBFS,
            outputAnalysis.rightLevelDBFS,
            outputAnalysis.longestCallbackGapMs,
            outputAnalysis.longestNonSilentGapMs,
            outputAnalysis.gapsOver100Ms
        ))
        lines.append("boundary_violations: \(boundaryViolations)")
        lines.append("counts: state_changes=\(stateTransitionCount) connect_steps=\(connectStepCount)")
        lines.append("timeline:")
        for entry in entries {
            lines.append("  +\(entry.monotonicMs)ms [\(entry.category)] \(entry.detail)")
        }
        return lines.joined(separator: "\n")
    }
}

public final class ReceiverDiagnosticsLog: @unchecked Sendable {
    private struct Storage {
        var entries: [ReceiverDiagnosticsEntry] = []
        var stateTransitions: Int = 0
        var connectSteps: Int = 0
        var lastCodecSummary: String?
        var maxObservedRoutes: Int = 0
        var maxObservedOutputs: Int = 0
        var maxEntries: Int
    }

    private let lock: OSAllocatedUnfairLock<Storage>
    private let linkAliases = DiagnosticsLinkAliasTable()

    public init(maxEntries: Int = 500) {
        self.lock = OSAllocatedUnfairLock(initialState: Storage(maxEntries: max(32, maxEntries)))
    }

    public func alias(for linkID: UUID) -> String {
        linkAliases.alias(for: linkID)
    }

    public func alias(forOptional linkID: UUID?) -> String? {
        linkAliases.alias(forOptional: linkID)
    }

    public func record(monotonicMs: UInt64, category: String, detail: String) {
        lock.withLock { s in
            if category == "state" {
                s.stateTransitions += 1
            } else if category == "connect" {
                s.connectSteps += 1
            }
            s.entries.append(ReceiverDiagnosticsEntry(monotonicMs: monotonicMs, category: category, detail: detail))
            if s.entries.count > s.maxEntries {
                s.entries.removeFirst(s.entries.count - s.maxEntries)
            }
        }
    }

    public func recordCodec(_ codec: NegotiatedAudioCodec, monotonicMs: UInt64) {
        let summary = codec.diagnosticSummary
        lock.withLock { s in
            s.lastCodecSummary = summary
            s.connectSteps += 1
            s.entries.append(ReceiverDiagnosticsEntry(monotonicMs: monotonicMs, category: "codec", detail: summary))
            if s.entries.count > s.maxEntries {
                s.entries.removeFirst(s.entries.count - s.maxEntries)
            }
        }
    }

    public func observeRouteAndOutputCounts(routes: Int, outputs: Int) {
        lock.withLock { s in
            if routes > s.maxObservedRoutes { s.maxObservedRoutes = routes }
            if outputs > s.maxObservedOutputs { s.maxObservedOutputs = outputs }
        }
    }

    public func snapshot(
        monotonicMs: UInt64,
        machine: ReceiverMachine,
        activeRouteCount: Int,
        activeOutputCount: Int,
        maxObservedRoutesOverride: Int? = nil,
        maxObservedOutputsOverride: Int? = nil,
        telemetry: AudioLinkTelemetry,
        outputAnalysis: OutputAudioAnalysis
    ) -> ReceiverDiagnosticsSnapshot {
        let captured = lock.withLock { s in
            (s.entries, s.stateTransitions, s.connectSteps, s.lastCodecSummary, s.maxObservedRoutes, s.maxObservedOutputs)
        }
        return ReceiverDiagnosticsSnapshot(
            monotonicMs: monotonicMs,
            listenerState: DiagnosticsSanitizer.listenerStateName(machine.state.listener),
            outputState: DiagnosticsSanitizer.outputStateName(machine.state.output),
            activeLinkShortID: linkAliases.alias(forOptional: machine.state.active?.id),
            activePhase: machine.state.active.map { $0.phase.descriptionForDiag } ?? "idle",
            stagedLinkShortID: linkAliases.alias(forOptional: machine.state.staged?.id),
            routedLinkShortID: linkAliases.alias(forOptional: machine.routedLinkID),
            controlDelayed: machine.isControlDelayed,
            activeRouteCount: activeRouteCount,
            maxObservedConcurrentRoutes: max(captured.4, maxObservedRoutesOverride ?? activeRouteCount),
            activeOutputCount: activeOutputCount,
            maxObservedConcurrentOutputs: max(captured.5, maxObservedOutputsOverride ?? activeOutputCount),
            rxAudioPackets: machine.state.active?.rx ?? 0,
            roundTripMs: telemetry.roundTripMs,
            roundTripStale: telemetry.roundTripStale,
            jitterMs: telemetry.jitterMs,
            packetLossPercent: telemetry.packetLossPercent,
            negotiatedCodecSummary: captured.3,
            outputAnalysis: outputAnalysis,
            boundaryViolations: machine.state.violations,
            stateTransitionCount: captured.1,
            connectStepCount: captured.2,
            entries: captured.0
        )
    }
}
