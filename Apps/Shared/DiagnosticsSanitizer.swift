// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import os

// MARK: - Diagnostics Sanitization & Per-Report Link Aliases

/// Assigns short opaque per-log aliases (`link-1`, `link-2`, ...) for link UUIDs so exported
/// diagnostics never expose raw link identifiers, credential revisions, Tailscale IPv4 addresses,
/// or interface indices.
public final class DiagnosticsLinkAliasTable: @unchecked Sendable {
    private struct Storage {
        var nextIndex: UInt64 = 1
        var aliases: [UUID: String] = [:]
        var order: [UUID] = []
        let maxEntries: Int
    }

    private let lock: OSAllocatedUnfairLock<Storage>

    public init(maxEntries: Int = 1_024) {
        self.lock = OSAllocatedUnfairLock(initialState: Storage(maxEntries: max(64, maxEntries)))
    }

    public func alias(for id: UUID) -> String {
        lock.withLock { s in
            if let existing = s.aliases[id] {
                return existing
            }
            let assigned = "link-\(s.nextIndex)"
            s.nextIndex &+= 1
            s.aliases[id] = assigned
            s.order.append(id)
            if s.order.count > s.maxEntries {
                let oldest = s.order.removeFirst()
                s.aliases.removeValue(forKey: oldest)
            }
            return assigned
        }
    }

    public func alias(forOptional id: UUID?) -> String? {
        id.map(alias(for:))
    }
}

/// Allowlisted state formatters for exported diagnostics so associated values (Tailscale IPv4
/// addresses, interface indices, ports, raw OS error text) can never leak into exported reports.
public enum DiagnosticsSanitizer {
    public static func listenerStateName(_ state: ListenerState) -> String {
        switch state {
        case .stopped:
            return "stopped"
        case .listening:
            return "listening"
        case .unavailable:
            return "unavailable"
        case .portInUse:
            return "port_in_use"
        }
    }

    public static func outputStateName(_ state: OutputState) -> String {
        switch state {
        case .stopped:
            return "stopped"
        case .starting:
            return "starting"
        case .running:
            return "running"
        case .deviceMissing:
            return "device_missing"
        case .failed:
            return "failed"
        }
    }

    public static func senderStatusName(_ status: SenderConnectionStatus) -> String {
        switch status {
        case .stopped:
            return "stopped"
        case .waitingForPermission:
            return "waiting_for_permission"
        case .waitingForActivation:
            return "waiting_for_activation"
        case .connecting:
            return "connecting"
        case .verifying:
            return "verifying"
        case .recovering:
            return "recovering"
        case .connected:
            return "connected"
        }
    }

    public static func signalFailureName(_ failure: SignalFailure) -> String {
        switch failure {
        case .plainBusy:
            return "plain_busy"
        case .plainVersion:
            return "plain_version"
        case .timeout:
            return "timeout"
        case .cancelled:
            return "cancelled"
        case .unavailable:
            return "unavailable"
        case .boundaryViolation:
            return "boundary_violation"
        case .badTag:
            return "bad_tag"
        case .notRecognised:
            return "not_recognised"
        case .busy:
            return "busy"
        case .noCandidate:
            return "no_candidate"
        case .malformed:
            return "malformed"
        case .internalError:
            return "internal_error"
        }
    }
}
