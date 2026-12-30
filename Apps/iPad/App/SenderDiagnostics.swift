// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import MicLinkRTC
import os

// MARK: - Memory-Only Sender Diagnostics (No Secrets, No Audio, Never Written to Disk)

public struct SenderDiagnosticsEntry: Equatable, Sendable {
    public let monotonicMs: UInt64
    public let category: String
    public let detail: String
}

public struct SenderDiagnosticsSnapshot: Equatable, Sendable {
    public let monotonicMs: UInt64
    public let simulatorToneEnabled: Bool
    public let connectionStatus: SenderConnectionStatus
    public let wanted: Bool
    public let muted: Bool
    public let isSending: Bool
    public let captureState: String
    public let activeLinkShortID: String?
    public let stagedLinkShortID: String?
    public let txAudioPackets: UInt64
    public let macReportedRxPackets: UInt64
    public let roundTripMs: Double?
    public let roundTripStale: Bool
    public let packetLossPercent: Double?
    public let inputLevelDBFS: Float
    public let negotiatedCodecSummary: String?
    public let runningCaptureUnits: Int
    public let maxRunningCaptureUnits: Int
    public let boundaryViolations: Int
    public let stateTransitionCount: Int
    public let connectStepCount: Int
    public let entries: [SenderDiagnosticsEntry]

    public func exportText() -> String {
        var lines: [String] = []
        lines.append("SkyMic iPad Diagnostics (in-memory)")
        lines.append("monotonic_ms: \(monotonicMs)")
        lines.append("simulator_tone: \(simulatorToneEnabled)")
        lines.append("status: \(DiagnosticsSanitizer.senderStatusName(connectionStatus)) wanted=\(wanted) sending=\(isSending) muted=\(muted)")
        lines.append("capture: \(captureState)")
        lines.append("active_link: \(activeLinkShortID ?? "none") staged_link: \(stagedLinkShortID ?? "none")")
        lines.append("packets: tx=\(txAudioPackets) mac_rx=\(macReportedRxPackets)")
        if let rtt = roundTripMs {
            lines.append(String(format: "rtt_ms: %.1f%@", rtt, roundTripStale ? " (old)" : ""))
        } else {
            lines.append("rtt_ms: n/a")
        }
        if let loss = packetLossPercent {
            lines.append(String(format: "loss_pct: %.2f", loss))
        } else {
            lines.append("loss_pct: n/a")
        }
        lines.append(String(format: "input_level_dbfs: %.1f", inputLevelDBFS))
        lines.append("codec: \(negotiatedCodecSummary ?? "n/a")")
        lines.append("invariants: capture_units=\(runningCaptureUnits) max_capture_units=\(maxRunningCaptureUnits)")
        lines.append("boundary_violations: \(boundaryViolations)")
        lines.append("counts: state_changes=\(stateTransitionCount) connect_steps=\(connectStepCount)")
        lines.append("timeline:")
        for entry in entries {
            lines.append("  +\(entry.monotonicMs)ms [\(entry.category)] \(entry.detail)")
        }
        return lines.joined(separator: "\n")
    }
}

public final class SenderDiagnosticsLog: @unchecked Sendable {
    private struct Storage {
        var entries: [SenderDiagnosticsEntry] = []
        var stateTransitions: Int = 0
        var connectSteps: Int = 0
        var lastCodecSummary: String?
        var maxEntries: Int
    }

    private let lock: OSAllocatedUnfairLock<Storage>
    private let linkAliases = DiagnosticsLinkAliasTable()

    public init(maxEntries: Int = 400) {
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
            s.entries.append(SenderDiagnosticsEntry(monotonicMs: monotonicMs, category: category, detail: detail))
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
            s.entries.append(SenderDiagnosticsEntry(monotonicMs: monotonicMs, category: "codec", detail: summary))
            if s.entries.count > s.maxEntries {
                s.entries.removeFirst(s.entries.count - s.maxEntries)
            }
        }
    }

    public func snapshot(
        monotonicMs: UInt64,
        simulatorToneEnabled: Bool,
        machine: SenderMachine,
        txAudioPackets: UInt64,
        roundTripMs: Double?,
        roundTripStale: Bool = false,
        packetLossPercent: Double?,
        inputLevelDBFS: Float,
        runningCaptureUnits: Int = 0,
        maxRunningCaptureUnits: Int = 0
    ) -> SenderDiagnosticsSnapshot {
        let captured = lock.withLock { s in
            (s.entries, s.stateTransitions, s.connectSteps, s.lastCodecSummary)
        }
        return SenderDiagnosticsSnapshot(
            monotonicMs: monotonicMs,
            simulatorToneEnabled: simulatorToneEnabled,
            connectionStatus: machine.connectionStatus,
            wanted: machine.state.wanted,
            muted: machine.state.muted,
            isSending: machine.isSending(at: monotonicMs),
            captureState: CaptureStateWireName.name(for: machine.state.capture),
            activeLinkShortID: linkAliases.alias(forOptional: machine.state.active?.id),
            stagedLinkShortID: linkAliases.alias(forOptional: machine.state.staged?.id),
            txAudioPackets: txAudioPackets,
            macReportedRxPackets: machine.state.active?.rx ?? 0,
            roundTripMs: roundTripMs,
            roundTripStale: roundTripStale,
            packetLossPercent: packetLossPercent,
            inputLevelDBFS: inputLevelDBFS,
            negotiatedCodecSummary: captured.3,
            runningCaptureUnits: runningCaptureUnits,
            maxRunningCaptureUnits: maxRunningCaptureUnits,
            boundaryViolations: machine.state.violations,
            stateTransitionCount: captured.1,
            connectStepCount: captured.2,
            entries: captured.0
        )
    }
}
