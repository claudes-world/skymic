// SPDX-License-Identifier: MIT

import Foundation

// MARK: - CaptureState Wire Representation & Classification (via ControlCodec's CaptureStateWireName)

internal extension CaptureStateWireName {
    static let runningName: String = CaptureStateWireName.name(for: .running)

    static let knownPauseNames: Set<String> = [
        CaptureStateWireName.name(for: .starting),
        CaptureStateWireName.name(for: .recovering),
        CaptureStateWireName.name(for: .noInputAvailable),
        CaptureStateWireName.name(for: .microphoneCoveredOrMuted("")),
        CaptureStateWireName.name(for: .interrupted("")),
        CaptureStateWireName.name(for: .needsForeground),
    ]

    static let terminalNames: Set<String> = [
        CaptureStateWireName.name(for: .off),
        CaptureStateWireName.name(for: .permissionDenied),
        CaptureStateWireName.name(for: .needsUserStart),
        CaptureStateWireName.name(for: .hardwareFailure("")),
    ]

    static func isValid(_ name: String) -> Bool {
        allNames.contains(name)
    }

    static func isKnownPause(_ name: String) -> Bool {
        knownPauseNames.contains(name)
    }

    static func isTerminal(_ name: String) -> Bool {
        terminalNames.contains(name)
    }
}

internal extension CaptureState {
    var wireName: String {
        CaptureStateWireName.name(for: self)
    }

    var isKnownPause: Bool {
        switch self {
        case .starting, .recovering, .noInputAvailable, .microphoneCoveredOrMuted, .interrupted, .needsForeground:
            true
        case .off, .running, .permissionDenied, .needsUserStart, .hardwareFailure:
            false
        }
    }

    var isTerminalForSender: Bool {
        switch self {
        case .off, .permissionDenied, .needsUserStart, .hardwareFailure:
            true
        case .starting, .recovering, .running, .noInputAvailable, .microphoneCoveredOrMuted, .interrupted, .needsForeground:
            false
        }
    }

    var haltReason: String {
        switch self {
        case .permissionDenied:
            "Microphone permission denied — enable it in Settings, then tap Start"
        case .needsUserStart:
            "Audio services reset — tap Start to resume"
        case .hardwareFailure:
            CaptureFailureCategory.hardwareError.displayText
        case .off:
            "Capture stopped unexpectedly"
        default:
            "Capture stopped"
        }
    }
}

internal extension CaptureEvent {
    var wireName: String {
        CaptureStateWireName.name(forEvent: self)
    }

    var isKnownPause: Bool {
        switch self {
        case .starting, .recovering, .noInputAvailable, .microphoneCoveredOrMuted, .interrupted, .needsForeground:
            true
        case .off, .running, .permissionDenied, .needsUserStart, .hardwareFailure:
            false
        }
    }

    var isTerminalForSender: Bool {
        switch self {
        case .off, .permissionDenied, .needsUserStart, .hardwareFailure:
            true
        case .starting, .recovering, .running, .noInputAvailable, .microphoneCoveredOrMuted, .interrupted, .needsForeground:
            false
        }
    }

    var haltReason: String {
        switch self {
        case .permissionDenied:
            "Microphone permission denied — enable it in Settings, then tap Start"
        case .needsUserStart:
            "Audio services reset — tap Start to resume"
        case let .hardwareFailure(failure):
            failure.displayText
        case .off:
            "Capture stopped unexpectedly"
        default:
            "Capture stopped"
        }
    }
}

// MARK: - Slot Readiness & Boundary Helpers

internal extension Slot {
    /// Boundary readiness: committed locally, ICE connected, DTLS connected, and selected UDP pair
    /// positively verified against both addresses and the recorded local interface index.
    var isVerified: Bool {
        guard committed, ice, dtls, let boundary, let selected else {
            return false
        }
        return selected == boundary
    }

    /// True if a selected pair has been reported and disagrees with the recorded link boundary.
    var hasBoundaryMismatch: Bool {
        guard let boundary, let selected else { return false }
        return selected != boundary
    }

    /// True if the boundary mismatch violates the local address or local interface index.
    var hasLocalBoundaryViolation: Bool {
        guard let boundary, let selected else { return false }
        return selected.localAddress != boundary.localAddress
            || selected.localInterfaceIndex != boundary.localInterfaceIndex
    }

    /// Prunes entries from `sentAt` that are strictly older than `maxAgeMs` at `nowMs`.
    mutating func pruneSentAt(nowMs: UInt64, maxAgeMs: UInt64) {
        sentAt = sentAt.filter { _, sentTime in
            nowMs >= sentTime && (nowMs - sentTime) <= maxAgeMs
        }
    }

    /// Checks whether `ack` echoes a message sent at or within `maxAgeMs` of `nowMs`.
    func isFreshAck(_ ackSeq: UInt64, nowMs: UInt64, maxAgeMs: UInt64) -> Bool {
        guard ackSeq > 0, let sentTime = sentAt[ackSeq], nowMs >= sentTime else {
            return false
        }
        return (nowMs - sentTime) <= maxAgeMs
    }
}

// MARK: - Deterministic Alarm Helpers

internal extension MachineState {
    func alarm(kind: TimerKind, link: UUID?) -> Alarm? {
        alarms.first { $0.kind == kind && $0.link == link }
    }

    func hasAlarm(kind: TimerKind, link: UUID?) -> Bool {
        alarm(kind: kind, link: link) != nil
    }

    /// Arms a one-shot timer for `(kind, link)`, replacing and cancelling any prior alarm for that scope.
    mutating func arm(
        kind: TimerKind,
        link: UUID?,
        delayMs: UInt64,
        nowMs: UInt64,
        epoch overrideEpoch: UInt64? = nil,
        into effects: inout [Effect]
    ) {
        let ep = overrideEpoch ?? epoch
        if let existing = alarm(kind: kind, link: link) {
            alarms.remove(existing)
            effects.append(.cancel(epoch: ep, existing))
        }
        let token = nextToken
        nextToken &+= 1
        let (sum, overflow) = nowMs.addingReportingOverflow(delayMs)
        let dueMs = overflow ? UInt64.max : sum
        let newAlarm = Alarm(kind: kind, link: link, token: token, dueMs: dueMs)
        alarms.insert(newAlarm)
        effects.append(.arm(epoch: ep, newAlarm))
    }

    /// Rearms an already-delivered (one-shot) early wake for its remaining duration until `dueMs`.
    mutating func rearmEarlyWake(
        _ earlyAlarm: Alarm,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        alarms.remove(earlyAlarm)
        let token = nextToken
        nextToken &+= 1
        let replacement = Alarm(kind: earlyAlarm.kind, link: earlyAlarm.link, token: token, dueMs: earlyAlarm.dueMs)
        alarms.insert(replacement)
        effects.append(.arm(epoch: epoch, replacement))
    }

    /// Arms a timer only if no alarm for `(kind, link)` is currently active.
    mutating func armIfNotArmed(
        kind: TimerKind,
        link: UUID?,
        delayMs: UInt64,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard !hasAlarm(kind: kind, link: link) else { return }
        arm(kind: kind, link: link, delayMs: delayMs, nowMs: nowMs, into: &effects)
    }

    /// Cancels any active alarm matching `(kind, link)`.
    mutating func cancel(
        kind: TimerKind,
        link: UUID?,
        epoch overrideEpoch: UInt64? = nil,
        into effects: inout [Effect]
    ) {
        let ep = overrideEpoch ?? epoch
        guard let existing = alarm(kind: kind, link: link) else { return }
        alarms.remove(existing)
        effects.append(.cancel(epoch: ep, existing))
    }

    /// Cancels all alarms scoped to `linkID` in deterministic `(dueMs, token)` order.
    mutating func cancelAll(
        forLink linkID: UUID,
        epoch overrideEpoch: UInt64? = nil,
        into effects: inout [Effect]
    ) {
        let ep = overrideEpoch ?? epoch
        let matching = alarms
            .filter { $0.link == linkID }
            .sorted { lhs, rhs in
                if lhs.dueMs != rhs.dueMs { return lhs.dueMs < rhs.dueMs }
                return lhs.token < rhs.token
            }
        for alarm in matching {
            alarms.remove(alarm)
            effects.append(.cancel(epoch: ep, alarm))
        }
    }

    /// Cancels every active alarm in deterministic `(dueMs, token)` order.
    mutating func cancelAllAlarms(
        epoch overrideEpoch: UInt64? = nil,
        into effects: inout [Effect]
    ) {
        let ep = overrideEpoch ?? epoch
        let ordered = alarms.sorted { lhs, rhs in
            if lhs.dueMs != rhs.dueMs { return lhs.dueMs < rhs.dueMs }
            return lhs.token < rhs.token
        }
        alarms.removeAll()
        for alarm in ordered {
            effects.append(.cancel(epoch: ep, alarm))
        }
    }
}

// MARK: - SDP Validation

internal func isValidSDP(_ data: Data) -> Bool {
    guard data.count >= Timing.minSDPBytes, data.count <= Timing.maxSDPBytes else {
        return false
    }
    return String(data: data, encoding: .utf8) != nil
}
