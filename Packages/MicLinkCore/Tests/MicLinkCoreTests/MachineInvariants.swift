// SPDX-License-Identifier: MIT

import Foundation
@testable import MicLinkCore

// MARK: - Inspectable Machine Protocols (Test-Only, for Independent Checking & Mutation Wrappers)

protocol InspectableSender: Machine {
    var isSeeking: Bool { get }
    var isConnected: Bool { get }
    var connectionStatus: SenderConnectionStatus { get }
    var terminalReason: SenderTerminalReason? { get }
    func isSending(at nowMs: UInt64) -> Bool
}

protocol InspectableReceiver: Machine {
    var routedLinkID: UUID? { get }
    var controlDelayedLinks: Set<UUID> { get }
    var activeStallCause: ReceiverStallCause? { get }
    var pendingMuteRequest: ReceiverPendingMuteRequest? { get }
    var lastMuteError: ReceiverMuteError? { get }
    var canRequestMute: Bool { get }
}

extension InspectableReceiver {
    var isControlDelayed: Bool {
        guard let activeID = state.active?.id else { return false }
        return controlDelayedLinks.contains(activeID)
    }
}

extension SenderMachine: InspectableSender {}
extension ReceiverMachine: InspectableReceiver {}

// MARK: - Shared Ledger Types

struct AlarmScope: Hashable, Sendable {
    let kind: TimerKind
    let link: UUID?
}

struct ScheduledAlarmEntry: Equatable, Sendable {
    let epoch: UInt64
    let alarm: Alarm
}

enum SenderShutdownRelease: Hashable, Sendable {
    case stop(epoch: UInt64)
    case gateClose(epoch: UInt64, linkID: UUID)
    case linkBye(epoch: UInt64, linkID: UUID, reason: String)
    case linkClose(epoch: UInt64, linkID: UUID)
    case cancelAlarm(epoch: UInt64, alarm: Alarm)
}

enum ReceiverShutdownRelease: Hashable, Sendable {
    case cancelPairing
    case stopListener
    case stopOutput
    case detachRoute(linkID: UUID)
    case ticketCloseRefusal(linkID: UUID, ticket: UUID)
    case linkBye(epoch: UInt64, linkID: UUID, reason: String)
    case linkClose(epoch: UInt64, linkID: UUID)
    case cancelAlarm(epoch: UInt64, alarm: Alarm)
}

@inline(__always)
private func satAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? UInt64.max : sum
}

// MARK: - Independent Capture State Classification
//
// Deliberately does NOT call product helpers (`CaptureState.isKnownPause`,
// `CaptureState.isTerminalForSender`, `CaptureState.wireName`, or `CaptureStateWireName.*`),
// so a mistaken classification in product code cannot pass both the machine and the ledger.

enum LedgerCaptureClass: Equatable, Sendable {
    case running
    case knownPause
    case terminal
}

enum LedgerCaptureTable {
    static let allCasesForTesting: [CaptureEvent] = [
        .off,
        .starting,
        .recovering,
        .running,
        .permissionDenied,
        .noInputAvailable,
        .microphoneCoveredOrMuted,
        .interrupted,
        .needsForeground,
        .needsUserStart,
        .hardwareFailure(CaptureFailure(category: .hardwareError)),
    ]

    /// Exhaustive classification of every `CaptureEvent` case
    /// (`recovering` treated like `starting`: known pause).
    static func classify(_ event: CaptureEvent) -> LedgerCaptureClass {
        switch event {
        case .running:
            return .running
        case .starting,
             .recovering,
             .noInputAvailable,
             .microphoneCoveredOrMuted,
             .interrupted,
             .needsForeground:
            return .knownPause
        case .off,
             .permissionDenied,
             .needsUserStart,
             .hardwareFailure:
            return .terminal
        }
    }

    /// Exhaustive wire case name mapping (`CaptureState` case name
    /// without payload, including `recovering`).
    static func wireName(for event: CaptureEvent) -> String {
        switch event {
        case .off: return "off"
        case .starting: return "starting"
        case .recovering: return "recovering"
        case .running: return "running"
        case .permissionDenied: return "permissionDenied"
        case .noInputAvailable: return "noInputAvailable"
        case .microphoneCoveredOrMuted: return "microphoneCoveredOrMuted"
        case .interrupted: return "interrupted"
        case .needsForeground: return "needsForeground"
        case .needsUserStart: return "needsUserStart"
        case .hardwareFailure: return "hardwareFailure"
        }
    }

    /// Exhaustive classification of wire `capture` strings.
    /// Returns `nil` for unknown/invalid wire names.
    static func classifyWire(_ name: String) -> LedgerCaptureClass? {
        switch name {
        case "running":
            return .running
        case "starting",
             "recovering",
             "noInputAvailable",
             "microphoneCoveredOrMuted",
             "interrupted",
             "needsForeground":
            return .knownPause
        case "off",
             "permissionDenied",
             "needsUserStart",
             "hardwareFailure":
            return .terminal
        default:
            return nil
        }
    }

    static func isRunning(_ event: CaptureEvent) -> Bool {
        classify(event) == .running
    }

    static func isKnownPause(_ event: CaptureEvent) -> Bool {
        classify(event) == .knownPause
    }

    static func isTerminal(_ event: CaptureEvent) -> Bool {
        classify(event) == .terminal
    }

    static func isWireRunning(_ name: String?) -> Bool {
        guard let name else { return false }
        return classifyWire(name) == .running
    }

    static func isWireKnownPause(_ name: String?) -> Bool {
        guard let name else { return false }
        return classifyWire(name) == .knownPause
    }

    static func isWireValidNonTerminal(_ name: String) -> Bool {
        guard let cls = classifyWire(name) else { return false }
        return cls != .terminal
    }
}

// MARK: - Independent Ledger-Based Sender Invariant Checker
//
// Maintains its own complete ledger strictly from the event history and emitted effects —
// never relying on `before.state` or trusting the machine's own flags/timestamps as ground truth.
// Enforces:
//   (a) Alarm & effect fidelity: scheduled `.arm`/`.cancel` effects match `after.state.alarms`
//       exactly; every live link has an armed removal/watchdog alarm; no deadline is postponed
//       without a qualifying event; early wakes preserve the exact deadline.
//   (b) Selected-health & audio liveness: Sender never treats a link as healthy or sending
//       without qualifying selected proof, and `.report`/`.audio` deadlines stay within the 3000 ms sender watchdog's
//       3,000 ms bounds of the independently tracked last qualifying selected report / audio advance.
//   (c) Verification, credential & audio gate: `.gate(true)` exists only while wanted, committed,
//       verified with current post-pathChanged evidence, and matching active credential; closed before `.close`.
//   (d) Outstanding lifecycle effects & authorized halts: `.open`/`.create`/`.prepare`/`.negotiate`/`.applyAnswer`
//       match the staged lifecycle, and halts occur ONLY for expected causes (with a reason message
//       for non-explicit-stop halts).

struct SenderInvariantChecker: Sendable {
    enum OutstandingOp: Equatable, Sendable {
        case open(epoch: UInt64, device: DeviceID, revision: UUID)
        case create(epoch: UInt64, boundary: LinkBoundary)
        case prepare(epoch: UInt64)
        case negotiate(epoch: UInt64, session: UUID, offer: Data)
        case applyAnswer(epoch: UInt64, answer: Data)
    }

    struct ObservedControlReceipt: Sendable {
        let control: Control
        let receivedAfterChannelOpen: Bool
        let actualSentSeqAtReceipt: UInt64
    }

    struct LinkLedger: Sendable {
        let id: UUID
        let revision: UUID
        var phase: Slot.Phase
        var boundary: LinkBoundary? = nil
        var ice: Bool = false
        var dtls: Bool = false
        var selected: LinkBoundary? = nil
        var pathUncertain: Bool = false
        var committed: Bool = false
        var peerCreated: Bool = false
        var channelOpen: Bool = false
        var monitoring: Bool = false
        var healthy: Bool = false
        /// Actual sent state sequence observed from emitted `.send(.state)` effects (never hypothetical).
        var sentSeq: UInt64 = 0
        var sentAt: [UInt64: UInt64] = [:]
        var proofFloor: UInt64 = 0
        var seenSeq: UInt64 = 0
        var lastMuteRequestID: UInt64 = 0
        var rx: UInt64 = 0
        var baseline: UInt64 = 0
        var lastSelectedFlag: Bool = false
        var outputAvailable: Bool = false
        /// Receipt-time event ledger of controls observed during `.applying`, preserving whether
        /// `.channelOpen` was already true and the actual emitted `sentSeq` at receipt time.
        var applyingControlReceipts: [ObservedControlReceipt] = []
        /// Last qualifying report timestamp for `.report` deadline bound (active: selected only; staged: fresh verified).
        var lastQualifyingReportMs: UInt64? = nil
        /// Last qualifying SELECTED health receipt timestamp (for healthy active A Invariant b).
        var lastSelectedHealthMs: UInt64? = nil
        /// Anchor timestamp for `.audio` 3,000 ms deadline (monitoring start while running, pause->running, or rx advance).
        var lastAudioWatchdogAnchorMs: UInt64? = nil
        /// Last actual rx > baseline advance on fresh verified selected health (for capture `isSending` 1.5 s check).
        var lastAudioAdvanceMs: UInt64? = nil
        var outstandingOp: OutstandingOp? = nil

        var isLedgerVerified: Bool {
            guard committed, ice, dtls, !pathUncertain, let boundary, let selected else {
                return false
            }
            return selected == boundary
        }

        var hasBoundaryMismatch: Bool {
            guard let boundary, let selected else { return false }
            return selected != boundary
        }

        var hasLocalBoundaryViolation: Bool {
            guard let boundary, let selected else { return false }
            return selected.localAddress != boundary.localAddress
                || selected.localInterfaceIndex != boundary.localInterfaceIndex
        }

        func isFreshAck(_ ackSeq: UInt64, nowMs: UInt64) -> Bool {
            guard ackSeq > 0, let sentTime = sentAt[ackSeq], nowMs >= sentTime else { return false }
            return (nowMs - sentTime) <= Timing.senderEchoedSnapshotMaxAgeMs
        }

        mutating func pruneSentAt(nowMs: UInt64) {
            sentAt = sentAt.filter { _, sentTime in
                nowMs >= sentTime && (nowMs - sentTime) <= Timing.senderEchoedSnapshotMaxAgeMs
            }
        }
    }

    // Independent ledger state (never populated from `before.state` or `after.state`).
    private(set) var epoch: UInt64 = 0
    private(set) var wanted: Bool = false
    private(set) var foreground: Bool = false
    private(set) var muted: Bool = false
    private(set) var muteRevision: UInt64 = 0
    private(set) var permission: CapturePermission = .undetermined
    private(set) var captureStarted: Bool = false
    private(set) var captureSettings: CaptureSettings = CaptureSettings()
    private(set) var captureDeviceRunning: Bool = false
    private(set) var captureDeviceEpoch: UInt64? = nil
    private(set) var captureDeviceMuted: Bool? = nil
    private(set) var captureDeviceSettings: CaptureSettings? = nil
    private(set) var credential: UUID? = nil
    private(set) var pinnedRevision: UUID? = nil
    private(set) var capture: CaptureEvent = .off
    private(set) var everConnected: Bool = false
    private(set) var hasBegunSeeking: Bool = false
    private(set) var seeking: Bool = false
    private(set) var advisoryRetry: Bool = false
    private(set) var refusals: [UUID: UInt64] = [:]

    private(set) var scheduledAlarms: [ScheduledAlarmEntry] = []
    private(set) var openGates: Set<UUID> = []
    private(set) var active: LinkLedger? = nil
    private(set) var staged: LinkLedger? = nil

    private(set) var pendingPermissionEpoch: UInt64? = nil
    private(set) var pendingStartEpoch: UInt64? = nil
    private(set) var pendingRetryCaptureEpoch: UInt64? = nil
    private(set) var isShutdown: Bool = false
    private(set) var shutdownSnapshot: MachineState? = nil
    private(set) var shutdownTerminalReason: SenderTerminalReason? = nil
    private(set) var lastHaltCause: String? = nil
    private(set) var expectedTerminalReason: SenderTerminalReason? = nil

    // Helpers for scheduled alarm ledger.
    func scheduledAlarm(kind: TimerKind, link: UUID?) -> ScheduledAlarmEntry? {
        scheduledAlarms.first { $0.alarm.kind == kind && $0.alarm.link == link }
    }

    private mutating func removeScheduled(epoch ep: UInt64, alarm: Alarm) -> Bool {
        if let idx = scheduledAlarms.firstIndex(where: { $0.epoch == ep && $0.alarm == alarm }) {
            scheduledAlarms.remove(at: idx)
            return true
        }
        return false
    }

    private func isTimerGuardSatisfiedInLedger(_ alarm: Alarm) -> Bool {
        guard wanted else { return false }
        switch alarm.kind {
        case .retry:
            return alarm.link == nil && seeking && staged == nil
        case .open:
            guard let id = alarm.link, let s = staged else { return false }
            return s.id == id && s.phase == .opening
        case .negotiation:
            guard let id = alarm.link, let s = staged else { return false }
            switch s.phase {
            case .creating, .preparing, .negotiating, .applying:
                return s.id == id
            default:
                return false
            }
        case .verify:
            guard let id = alarm.link, let s = staged else { return false }
            return s.id == id && s.phase == .verifying
        case .snapshot:
            guard let id = alarm.link, let slot = linkLedger(for: id) else { return false }
            return slot.channelOpen && slot.committed && slot.monitoring
        case .report:
            guard let id = alarm.link, let slot = linkLedger(for: id) else { return false }
            return slot.monitoring
        case .audio:
            guard let id = alarm.link, let slot = linkLedger(for: id) else { return false }
            return slot.monitoring && LedgerCaptureTable.isRunning(capture)
        case .answer, .health, .sender, .drop, .outputRetry, .outputStop, .recheck, .muteConfirm:
            return false
        }
    }

    private func linkLedger(for id: UUID) -> LinkLedger? {
        if let a = active, a.id == id { return a }
        if let s = staged, s.id == id { return s }
        return nil
    }

    /// Validates all Sender invariants across one `step` transition using ONLY the independent ledger,
    /// the incoming event, the emitted effects (in order), and the final observable machine state.
    mutating func check<S: InspectableSender>(
        event: Event,
        nowMs: UInt64,
        after: S,
        effects: [Effect]
    ) -> String? {
        if isShutdown {
            if !effects.isEmpty {
                return "Shutdown invariant violated: Sender emitted \(effects) after terminal shutdown"
            }
            if let snap = shutdownSnapshot, after.state != snap {
                return "Shutdown invariant violated: Sender mutated state after terminal shutdown"
            }
            if after.terminalReason != shutdownTerminalReason {
                return "Shutdown invariant violated: Sender mutated terminalReason after terminal shutdown"
            }
            return nil
        }

        let wasWanted = wanted
        let prevEpoch = epoch
        var enteringShutdown = false
        var expectedShutdownReleases: [SenderShutdownRelease: Int] = [:]
        func addShutdownRelease(_ token: SenderShutdownRelease) {
            expectedShutdownReleases[token, default: 0] += 1
        }
        func consumeShutdownRelease(_ token: SenderShutdownRelease, idx: Int) -> String? {
            guard let count = expectedShutdownReleases[token], count > 0 else {
                return "Shutdown multiset violated: Sender effect[\(idx)] emitted duplicate or unexpected release \(token)"
            }
            if count == 1 {
                expectedShutdownReleases.removeValue(forKey: token)
            } else {
                expectedShutdownReleases[token] = count - 1
            }
            return nil
        }

        // Per-step allowed alarm arms (scope -> exact allowed dueMs values).
        // Any `.arm` NOT matching an entry here is a deadline postponement or unauthorized arm!
        var allowedArms: [AlarmScope: [UInt64]] = [:]
        @inline(__always)
        func allowArm(_ kind: TimerKind, _ link: UUID?, dueMs: UInt64) {
            allowedArms[AlarmScope(kind: kind, link: link), default: []].append(dueMs)
        }

        // Per-step expectations & authorizations derived strictly from `event` + ledger.
        var haltAuthorized = false
        var haltMustOccur = false
        var haltRequiresMessage = false
        var haltReasonLabel = ""
        var haltExpectedTerminalReason: SenderTerminalReason? = nil
        var haltPermissionResult: CapturePermission = .undetermined

        var expectRequestPermissionEffect = false
        var expectCheckPermissionStatusEffect = false
        var expectStartEffect = false
        var expectMuteEffect = false
        var expectApplySettingsEffect = false
        var expectedRemoteMuteRequests: [(epoch: UInt64, linkID: UUID, muted: Bool, observedMuteRev: UInt64)] = []
        var expectedOpenAllowed = false
        var expectedCreateAllowed: (id: UUID, boundary: LinkBoundary)? = nil
        var expectedPrepareAllowed: UUID? = nil
        var expectedNegotiateAllowed: UUID? = nil
        var expectedApplyAnswerAllowed: UUID? = nil
        var expectedRetryCaptureAllowed = false
        var expectedRecheckIDs: Set<UUID> = []

        var closedLinksInEvent: Set<UUID> = []
        var closingLinkSnapshots: [UUID: LinkLedger] = [:]
        var promotedWinnerID: UUID? = nil
        var startedMonitoringThisStep: Set<UUID> = []
        var expectedInitialMonitorStateSeq: [UUID: UInt64] = [:]
        var captureModeTransitionedThisStep = false
        var recoveryEnteredThisStep = false

        // Independent declarative specification of control receipt & terminal revocation:
        // Records provenance (`receivedAfterChannelOpen`) and actual emitted `sentSeq` strictly at receipt time.
        // Pre-`.channelOpen` controls are recorded as unauthenticated and can NEVER trigger revocation or
        // link mutations even if `.channelOpen` arrives later.
        func recordControlReceiptInLedger(id: UUID, control: Control) {
            let isAct = (active?.id == id)
            guard var slot = isAct ? active : staged, slot.id == id else { return }
            let receipt = ObservedControlReceipt(
                control: control,
                receivedAfterChannelOpen: slot.channelOpen,
                actualSentSeqAtReceipt: slot.sentSeq
            )
            if slot.phase == .applying {
                slot.applyingControlReceipts.append(receipt)
                if isAct { active = slot } else { staged = slot }
                return
            }
            guard slot.committed else { return }
            evaluateControlReceiptInLedger(id: id, receipt: receipt)
        }

        func evaluateControlReceiptInLedger(id: UUID, receipt: ObservedControlReceipt) {
            // Contract violation: control received before `.channelOpen` is dropped and never acquires
            // authentication retroactively.
            guard receipt.receivedAfterChannelOpen else { return }
            let isAct = (active?.id == id)
            guard var slot = isAct ? active : staged, slot.id == id, slot.committed else { return }
            let control = receipt.control

            switch control {
            case let .health(seq, ack, rx, selected, output):
                if seq == 0 {
                    // Protocol error -> closes link.
                    closedLinksInEvent.insert(id)
                    handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                    return
                }
                if seq <= slot.seenSeq { return }
                if ack > receipt.actualSentSeqAtReceipt || rx < slot.rx {
                    closedLinksInEvent.insert(id)
                    handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                    return
                }

                slot.seenSeq = seq
                slot.outputAvailable = output
                slot.lastSelectedFlag = selected
                slot.rx = rx

                guard slot.isLedgerVerified else {
                    slot.baseline = rx
                    if isAct { active = slot } else { staged = slot }
                    return
                }

                guard slot.isFreshAck(ack, nowMs: nowMs) else {
                    slot.baseline = rx
                    if isAct { active = slot } else { staged = slot }
                    return
                }

                // Unselected health on incumbent A NEVER renews .report/.audio!
                if isAct && !selected {
                    slot.baseline = rx
                    active = slot
                    return
                }

                // Qualifying fresh report -> `.report` deadline renewal allowed.
                slot.lastQualifyingReportMs = nowMs
                if selected {
                    slot.lastSelectedHealthMs = nowMs
                }
                allowArm(.report, id, dueMs: satAdd(nowMs, Timing.senderReportDeadlineMs))

                guard ack >= slot.proofFloor else {
                    slot.baseline = rx
                    if isAct { active = slot } else { staged = slot }
                    return
                }

                if !isAct && !selected {
                    slot.baseline = rx
                    staged = slot
                    return
                }

                let hasProgress: Bool
                let captureClass = LedgerCaptureTable.classify(capture)
                switch captureClass {
                case .running:
                    if rx > slot.baseline {
                        slot.baseline = rx
                        slot.lastAudioAdvanceMs = nowMs
                        slot.lastAudioWatchdogAnchorMs = nowMs
                        allowArm(.audio, id, dueMs: satAdd(nowMs, Timing.senderAudioDeadlineMs))
                        hasProgress = true
                    } else {
                        hasProgress = false
                    }
                case .knownPause:
                    slot.baseline = rx
                    hasProgress = true
                case .terminal:
                    hasProgress = false
                }

                if isAct { active = slot } else { staged = slot }

                if selected && hasProgress {
                    promotedWinnerID = id
                    let targetPhase: Slot.Phase = (captureClass == .knownPause) ? .paused : .receiving
                    if isAct {
                        active?.healthy = true
                        active?.phase = targetPhase
                        if let loser = staged {
                            closingLinkSnapshots[loser.id] = loser
                            closedLinksInEvent.insert(loser.id)
                            staged = nil
                        }
                    } else {
                        var winner = staged!
                        winner.healthy = true
                        winner.phase = targetPhase
                        if let loser = active {
                            closingLinkSnapshots[loser.id] = loser
                            closedLinksInEvent.insert(loser.id)
                        }
                        active = winner
                        staged = nil
                    }
                    seeking = false
                    everConnected = true
                    advisoryRetry = false
                    refusals.removeAll()
                }

            case let .muteRequest(seq, reqID, wantedMuted, observedMuteRev):
                if seq == 0 || reqID == 0 {
                    closedLinksInEvent.insert(id)
                    handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                    return
                }
                if seq <= slot.seenSeq { return }
                slot.seenSeq = seq
                if isAct { active = slot } else { staged = slot }

                guard isAct, slot.revision == credential, wanted, captureStarted else { return }
                guard reqID > slot.lastMuteRequestID else { return }
                slot.lastMuteRequestID = reqID
                active = slot

                // SenderMachine validates provenance & deduplication and routes the
                // remote request synchronously to the authoritative runner via `.remoteMuteRequest`
                // without directly mutating `muted` or `muteRevision`.
                expectedRemoteMuteRequests.append((
                    epoch: prevEpoch,
                    linkID: id,
                    muted: wantedMuted,
                    observedMuteRev: observedMuteRev
                ))

            case let .bye(seq, reason):
                if seq == 0 {
                    closedLinksInEvent.insert(id)
                    handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                    return
                }
                if seq <= slot.seenSeq { return }
                slot.seenSeq = seq
                if isAct { active = slot } else { staged = slot }

                // Specification of terminal revocation from ledger observations:
                // Requires ONLY: receipt occurred after `.channelOpen`, link is committed on current epoch,
                // link revision matches active credential, and sequence is fresh (`seq > seenSeq`).
                // Independent of `.transport(dtlsConnected: ...)` / media verification!
                let qualifiesForTerminalRevocation = receipt.receivedAfterChannelOpen
                    && slot.committed
                    && slot.revision == credential
                if reason == "revoked" && qualifiesForTerminalRevocation {
                    haltAuthorized = true
                    haltMustOccur = true
                    haltRequiresMessage = true
                    haltReasonLabel = "revoked bye"
                    haltExpectedTerminalReason = .revokedByMac
                    if let a = active { closingLinkSnapshots[a.id] = a }
                    if let s = staged { closingLinkSnapshots[s.id] = s }
                    return
                }

                closedLinksInEvent.insert(id)
                handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)

            case let .pong(seq, _):
                if seq == 0 {
                    closedLinksInEvent.insert(id)
                    handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                    return
                }
                if seq <= slot.seenSeq { return }
                slot.seenSeq = seq
                if isAct { active = slot } else { staged = slot }

            case .state, .ping:
                closedLinksInEvent.insert(id)
                handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
            }
        }

        func handleLinkRemovedInLedger(id: UUID, isActive: Bool, isAdvisory: Bool, delayMs: UInt64) {
            if isActive {
                if let a = active { closingLinkSnapshots[id] = a }
                active = nil
                if wanted && hasBegunSeeking {
                    seeking = true
                    if staged == nil {
                        expectedOpenAllowed = true
                    }
                }
            } else {
                if let s = staged { closingLinkSnapshots[id] = s }
                staged = nil
                if wanted && seeking {
                    advisoryRetry = isAdvisory
                    allowArm(.retry, nil, dueMs: satAdd(nowMs, delayMs))
                }
            }
        }

        func beginMonitoringInLedger(slot: inout LinkLedger) {
            slot.monitoring = true
            slot.baseline = slot.rx
            slot.sentSeq &+= 1
            let initSeq = slot.sentSeq
            slot.sentAt[initSeq] = nowMs
            slot.pruneSentAt(nowMs: nowMs)
            slot.proofFloor = initSeq
            slot.lastQualifyingReportMs = nowMs
            startedMonitoringThisStep.insert(slot.id)
            expectedInitialMonitorStateSeq[slot.id] = initSeq
            allowArm(.snapshot, slot.id, dueMs: satAdd(nowMs, Timing.senderSnapshotIntervalMs))
            allowArm(.report, slot.id, dueMs: satAdd(nowMs, Timing.senderReportDeadlineMs))
            if LedgerCaptureTable.isRunning(capture) {
                slot.lastAudioWatchdogAnchorMs = nowMs
                allowArm(.audio, slot.id, dueMs: satAdd(nowMs, Timing.senderAudioDeadlineMs))
            }
        }

        func revalidateInLedger(id: UUID) {
            let isAct = (active?.id == id)
            guard var slot = isAct ? active : staged, slot.id == id else { return }
            if slot.hasBoundaryMismatch {
                if slot.hasLocalBoundaryViolation {
                    haltAuthorized = true
                    haltMustOccur = true
                    haltRequiresMessage = true
                    haltReasonLabel = "local boundary violation"
                    haltExpectedTerminalReason = .failure(.localBoundaryViolation)
                    return
                }
                closedLinksInEvent.insert(id)
                handleLinkRemovedInLedger(id: id, isActive: isAct, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                return
            }
            let nowVer = slot.isLedgerVerified
            if nowVer {
                if slot.channelOpen && !slot.monitoring {
                    beginMonitoringInLedger(slot: &slot)
                }
            } else {
                slot.healthy = false
            }
            if isAct { active = slot } else { staged = slot }
        }

        func handleStagedFailureInLedger(_ failure: SignalFailure) {
            guard let s = staged else { return }
            switch failure {
            case .busy, .noCandidate, .internalError:
                refusals.removeAll()
                advisoryRetry = false
                closedLinksInEvent.insert(s.id)
                handleLinkRemovedInLedger(id: s.id, isActive: false, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
            case .plainBusy, .plainVersion, .boundaryViolation, .badTag, .malformed, .timeout, .unavailable, .cancelled:
                closedLinksInEvent.insert(s.id)
                handleLinkRemovedInLedger(id: s.id, isActive: false, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
            case .notRecognised:
                if refusals[s.id] == nil {
                    refusals[s.id] = nowMs
                }
                let count = refusals.count
                let span: UInt64 = {
                    guard let lo = refusals.values.min(), let hi = refusals.values.max() else { return 0 }
                    return hi &- lo
                }()
                if count >= Timing.senderRefusalHaltCount && span >= Timing.senderRefusalHaltSpanMs {
                    haltAuthorized = true
                    haltMustOccur = true
                    haltRequiresMessage = true
                    haltReasonLabel = "repeated notRecognised refusals"
                    haltExpectedTerminalReason = .repeatedlyRefused
                } else {
                    closedLinksInEvent.insert(s.id)
                    handleLinkRemovedInLedger(id: s.id, isActive: false, isAdvisory: true, delayMs: Timing.senderAdvisoryRetryDelayMs)
                }
            }
        }

        // ---- 1. Apply incoming event to independent ledger ----
        switch event {
        case .shutdown:
            enteringShutdown = true
            if wanted {
                // Build expected release multiset strictly from pre-shutdown resource inventory.
                addShutdownRelease(.stop(epoch: prevEpoch))
                for slot in [active, staged].compactMap({ $0 }) {
                    addShutdownRelease(.linkClose(epoch: prevEpoch, linkID: slot.id))
                    if openGates.contains(slot.id) {
                        addShutdownRelease(.gateClose(epoch: prevEpoch, linkID: slot.id))
                    }
                    if slot.channelOpen && slot.committed {
                        addShutdownRelease(.linkBye(epoch: prevEpoch, linkID: slot.id, reason: "stop"))
                    }
                }
                for entry in scheduledAlarms {
                    addShutdownRelease(.cancelAlarm(epoch: entry.epoch, alarm: entry.alarm))
                }
                haltAuthorized = true
                haltMustOccur = true
                haltRequiresMessage = false
                haltReasonLabel = "shutdown"
                haltExpectedTerminalReason = .userStopped
                if let a = active { closingLinkSnapshots[a.id] = a }
                if let s = staged { closingLinkSnapshots[s.id] = s }
            }

        case let .start(_, rev):
            if !wanted && foreground && credential == rev {
                epoch &+= 1
                wanted = true
                permission = .pending
                captureStarted = false
                pinnedRevision = rev
                capture = .off
                everConnected = false
                hasBegunSeeking = false
                seeking = false
                advisoryRetry = false
                refusals.removeAll()
                expectedTerminalReason = nil
                expectRequestPermissionEffect = true
            }

        case .stop:
            if wanted {
                haltAuthorized = true
                haltMustOccur = true
                haltRequiresMessage = false
                haltReasonLabel = "explicit stop"
                haltExpectedTerminalReason = .userStopped
            }

        case let .mute(newMuted):
            let changed = (muted != newMuted)
            muted = newMuted
            muteRevision &+= 1
            if changed && wanted && captureStarted {
                expectMuteEffect = true
            }

        case .publishStateSnapshot:
            // Publishes current authoritative state without changing muted or advancing muteRevision.
            break

        case let .settings(newSettings):
            let changed = (captureSettings != newSettings)
            captureSettings = newSettings
            if changed && wanted && captureStarted {
                expectApplySettingsEffect = true
            }

        case let .foreground(isFg):
            foreground = isFg
            if isFg && wanted {
                if !captureStarted {
                    if permission == .pending {
                        expectCheckPermissionStatusEffect = true
                    } else if permission == .granted {
                        captureStarted = true
                        expectStartEffect = true
                    }
                } else {
                    if capture == .needsForeground {
                        expectedRetryCaptureAllowed = true
                    }
                    if seeking && staged == nil && !advisoryRetry && scheduledAlarm(kind: .retry, link: nil) != nil {
                        expectedOpenAllowed = true
                    }
                }
            }

        case let .permission(evEpoch, granted):
            if evEpoch == prevEpoch && wanted && permission == .pending {
                if pendingPermissionEpoch == evEpoch { pendingPermissionEpoch = nil }
                if granted {
                    permission = .granted
                    if foreground && !captureStarted {
                        captureStarted = true
                        expectStartEffect = true
                    }
                } else {
                    permission = .denied
                    capture = .permissionDenied
                    haltAuthorized = true
                    haltMustOccur = true
                    haltRequiresMessage = true
                    haltReasonLabel = "permission denied"
                    haltExpectedTerminalReason = .permissionDenied
                    haltPermissionResult = .denied
                }
            }

        case .pathChanged:
            if wanted {
                if var a = active {
                    a.selected = nil
                    a.pathUncertain = true
                    active = a
                    revalidateInLedger(id: a.id)
                }
                if !haltMustOccur, var s = staged {
                    s.selected = nil
                    s.pathUncertain = true
                    staged = s
                    revalidateInLedger(id: s.id)
                }
                if !haltMustOccur {
                    if let a = active, a.peerCreated {
                        expectedRecheckIDs.insert(a.id)
                    }
                    if let s = staged, s.peerCreated {
                        expectedRecheckIDs.insert(s.id)
                    }
                    if seeking && staged == nil && !advisoryRetry && scheduledAlarm(kind: .retry, link: nil) != nil {
                        expectedOpenAllowed = true
                    }
                }
            }

        case let .capture(evEpoch, newCapture):
            if evEpoch == prevEpoch && wanted && captureStarted {
                if pendingStartEpoch == evEpoch { pendingStartEpoch = nil }
                if pendingRetryCaptureEpoch == evEpoch { pendingRetryCaptureEpoch = nil }
                switch LedgerCaptureTable.classify(newCapture) {
                case .terminal:
                    capture = newCapture
                    haltAuthorized = true
                    haltMustOccur = true
                    haltRequiresMessage = true
                    haltReasonLabel = "terminal capture \(LedgerCaptureTable.wireName(for: newCapture))"
                    switch newCapture {
                    case .permissionDenied:
                        haltExpectedTerminalReason = .permissionDenied
                        haltPermissionResult = .denied
                    case .needsUserStart:
                        haltExpectedTerminalReason = .needsUserStart
                    case let .hardwareFailure(failure):
                        haltExpectedTerminalReason = .failure(.hardwareFailure(failure))
                    case .off:
                        haltExpectedTerminalReason = .failure(.captureStoppedUnexpectedly)
                    default:
                        haltExpectedTerminalReason = .failure(.captureStoppedUnexpectedly)
                    }

                case .running:
                    let oldCapture = capture
                    capture = newCapture
                    if oldCapture != newCapture {
                        if !hasBegunSeeking {
                            hasBegunSeeking = true
                            seeking = true
                            expectedOpenAllowed = true
                        } else if !LedgerCaptureTable.isRunning(oldCapture) {
                            // Returning from pause -> running.
                            captureModeTransitionedThisStep = true
                            for isAct in [true, false] {
                                guard var slot = isAct ? active : staged else { continue }
                                slot.baseline = slot.rx
                                slot.lastAudioAdvanceMs = nil
                                if isAct && slot.healthy {
                                    slot.phase = .verifying
                                }
                                if slot.monitoring {
                                    slot.lastAudioWatchdogAnchorMs = nowMs
                                    allowArm(.audio, slot.id, dueMs: satAdd(nowMs, Timing.senderAudioDeadlineMs))
                                }
                                if isAct { active = slot } else { staged = slot }
                            }
                        }
                    }

                case .knownPause:
                    let oldCapture = capture
                    capture = newCapture
                    if oldCapture != newCapture && LedgerCaptureTable.isRunning(oldCapture) {
                        // Entering pause.
                        captureModeTransitionedThisStep = true
                        for isAct in [true, false] {
                            guard var slot = isAct ? active : staged else { continue }
                            slot.lastAudioAdvanceMs = nil
                            slot.lastAudioWatchdogAnchorMs = nil
                            slot.baseline = slot.rx
                            if isAct && slot.healthy {
                                slot.phase = .paused
                            }
                            if isAct { active = slot } else { staged = slot }
                        }
                    }
                }
            }

        case let .startFailed(evEpoch, failure):
            if evEpoch == prevEpoch && wanted && captureStarted {
                if pendingStartEpoch == evEpoch { pendingStartEpoch = nil }
                haltAuthorized = true
                haltMustOccur = true
                haltRequiresMessage = true
                haltReasonLabel = "startFailed"
                haltExpectedTerminalReason = .failure(.captureStartFailed(failure))
            }

        case let .credential(active: newRev):
            let oldRev = credential
            credential = newRev
            if wanted && newRev != oldRev {
                haltAuthorized = true
                haltMustOccur = true
                haltRequiresMessage = true
                haltReasonLabel = "credential changed"
                haltExpectedTerminalReason = (newRev == nil) ? .credentialRemoved : .credentialChanged
            }

        case .storeFailed:
            break

        case let .link(evEpoch, id, linkEvent):
            if evEpoch == prevEpoch && wanted && (active?.id == id || staged?.id == id) {
                switch linkEvent {
                case let .opened(result):
                    if var s = staged, s.id == id, s.phase == .opening {
                        s.outstandingOp = nil
                        switch result {
                        case let .success(boundary):
                            s.boundary = boundary
                            s.phase = .creating
                            staged = s
                            expectedCreateAllowed = (id, boundary)
                            allowArm(.negotiation, id, dueMs: satAdd(nowMs, Timing.senderNegotiationTimeoutMs))
                        case let .failure(failure):
                            staged = s
                            handleStagedFailureInLedger(failure)
                        }
                    }

                case let .created(result):
                    if var s = staged, s.id == id, s.phase == .creating {
                        s.outstandingOp = nil
                        switch result {
                        case .success:
                            s.peerCreated = true
                            s.phase = .preparing
                            staged = s
                            expectedPrepareAllowed = id
                        case let .failure(failure):
                            staged = s
                            handleStagedFailureInLedger(failure)
                        }
                    }

                case let .prepared(result):
                    if var s = staged, s.id == id, s.phase == .preparing {
                        s.outstandingOp = nil
                        switch result {
                        case let .success(offerSDP):
                            if isValidSDP(offerSDP) {
                                s.phase = .negotiating
                                staged = s
                                expectedNegotiateAllowed = id
                            } else {
                                staged = s
                                handleStagedFailureInLedger(.malformed)
                            }
                        case let .failure(failure):
                            staged = s
                            handleStagedFailureInLedger(failure)
                        }
                    }

                case let .negotiated(result):
                    if var s = staged, s.id == id, s.phase == .negotiating {
                        s.outstandingOp = nil
                        switch result {
                        case let .success(answerSDP):
                            if isValidSDP(answerSDP) {
                                refusals.removeAll()
                                advisoryRetry = false
                                s.phase = .applying
                                staged = s
                                expectedApplyAnswerAllowed = id
                            } else {
                                staged = s
                                handleStagedFailureInLedger(.malformed)
                            }
                        case let .failure(failure):
                            staged = s
                            handleStagedFailureInLedger(failure)
                        }
                    }

                case let .applied(result):
                    if var s = staged, s.id == id, s.phase == .applying {
                        s.outstandingOp = nil
                        let observedReceipts = s.applyingControlReceipts
                        s.applyingControlReceipts = []
                        switch result {
                        case .success:
                            s.committed = true
                            s.phase = .verifying
                            staged = s
                            if s.hasBoundaryMismatch {
                                if s.hasLocalBoundaryViolation {
                                    haltAuthorized = true
                                    haltMustOccur = true
                                    haltRequiresMessage = true
                                    haltReasonLabel = "local boundary violation on apply"
                                    haltExpectedTerminalReason = .failure(.localBoundaryViolation)
                                } else {
                                    closedLinksInEvent.insert(id)
                                    handleLinkRemovedInLedger(id: id, isActive: false, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                                }
                            } else {
                                // specify commit-time outcome strictly from the
                                // receipt-time event ledger (`receivedAfterChannelOpen`, committed revision,
                                // and actual `sentSeq` at receipt time — never hypothetical `sentSeq` or `everDTLS`).
                                for receipt in observedReceipts {
                                    guard !haltMustOccur, staged?.id == id else { break }
                                    evaluateControlReceiptInLedger(id: id, receipt: receipt)
                                }
                                if !haltMustOccur, var surviving = staged, surviving.id == id {
                                    allowArm(.verify, id, dueMs: satAdd(nowMs, Timing.senderVerifyTimeoutMs))
                                    if surviving.isLedgerVerified && surviving.channelOpen && !surviving.monitoring {
                                        beginMonitoringInLedger(slot: &surviving)
                                        staged = surviving
                                    }
                                }
                            }
                        case let .failure(failure):
                            staged = s
                            handleStagedFailureInLedger(failure)
                        }
                    }

                case let .transport(ice, dtls, selected):
                    let isAct = (active?.id == id)
                    if var slot = isAct ? active : staged, slot.id == id, slot.phase != .opening {
                        slot.ice = ice
                        slot.dtls = dtls
                        slot.selected = selected
                        if ice && dtls, let b = slot.boundary, selected == b {
                            slot.pathUncertain = false
                        }
                        if isAct { active = slot } else { staged = slot }
                        revalidateInLedger(id: id)
                    }

                case .channelOpen:
                    let isAct = (active?.id == id)
                    if var slot = isAct ? active : staged, slot.id == id, slot.phase != .opening {
                        slot.channelOpen = true
                        if slot.isLedgerVerified && !slot.monitoring {
                            beginMonitoringInLedger(slot: &slot)
                        }
                        if isAct { active = slot } else { staged = slot }
                    }

                case let .control(control):
                    recordControlReceiptInLedger(id: id, control: control)

                case let .closed(failure):
                    if active?.id == id {
                        closedLinksInEvent.insert(id)
                        handleLinkRemovedInLedger(id: id, isActive: true, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                    } else if staged?.id == id {
                        handleStagedFailureInLedger(failure)
                    }

                case .answerReady, .packets:
                    break
                }
            }

        case let .fired(evEpoch, alarm):
            if evEpoch == prevEpoch, removeScheduled(epoch: evEpoch, alarm: alarm) {
                if isTimerGuardSatisfiedInLedger(alarm) {
                    if nowMs < alarm.dueMs {
                        // Early wake: ONLY rearming at exact original dueMs is permitted!
                        allowArm(alarm.kind, alarm.link, dueMs: alarm.dueMs)
                    } else {
                        switch alarm.kind {
                        case .retry:
                            expectedOpenAllowed = true
                        case .open, .negotiation, .verify:
                            if let s = staged, s.id == alarm.link {
                                closedLinksInEvent.insert(s.id)
                                handleLinkRemovedInLedger(id: s.id, isActive: false, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                            }
                        case .snapshot:
                            if let id = alarm.link, linkLedger(for: id) != nil {
                                allowArm(.snapshot, id, dueMs: satAdd(nowMs, Timing.senderSnapshotIntervalMs))
                            }
                        case .report, .audio:
                            if let id = alarm.link {
                                if staged?.id == id {
                                    closedLinksInEvent.insert(id)
                                    handleLinkRemovedInLedger(id: id, isActive: false, isAdvisory: false, delayMs: Timing.senderRetryDelayMs)
                                } else if var a = active, a.id == id {
                                    let wasSeeking = seeking
                                    a.healthy = false
                                    a.phase = .stalled
                                    if !wasSeeking {
                                        seeking = true
                                        recoveryEnteredThisStep = true
                                        active = a
                                        if staged == nil {
                                            expectedOpenAllowed = true
                                        }
                                    } else {
                                        active = a
                                    }
                                }
                            }
                        case .answer, .health, .sender, .drop, .outputRetry, .outputStop, .recheck, .muteConfirm:
                            break
                        }
                    }
                }
            }

        case .boot, .sleep, .wake, .pairing, .listenerFailed,
             .offer, .cancelled, .replied, .listener, .output, .deviceReturned, .blackHolePresent, .requestMute:
            break
        }

        // ---- 2. Validate EVERY emitted effect in exact order ----
        var sawRequestPermissionEffect = false
        var sawCheckPermissionStatusEffect = false
        var sawStartEffect = false
        var sawStopEffect = false
        var sawMuteEffect = false
        var sawApplySettingsEffect = false
        var sawNotifyEffect = false
        var closedInEffectsThisStep: Set<UUID> = []
        let expectedEffectEpoch = expectRequestPermissionEffect ? epoch : prevEpoch
        var newlyOpenedLinkID: UUID? = nil

        for (idx, effect) in effects.enumerated() {
            if enteringShutdown {
                switch effect {
                case let .stop(ep):
                    if let err = consumeShutdownRelease(.stop(epoch: ep), idx: idx) { return err }
                case let .cancel(ep, alarm):
                    if let err = consumeShutdownRelease(.cancelAlarm(epoch: ep, alarm: alarm), idx: idx) { return err }
                case let .link(ep, id, .gate(false)):
                    if let err = consumeShutdownRelease(.gateClose(epoch: ep, linkID: id), idx: idx) { return err }
                case let .link(ep, id, .send(.bye(_, reason))):
                    if let err = consumeShutdownRelease(.linkBye(epoch: ep, linkID: id, reason: reason), idx: idx) { return err }
                case let .link(ep, id, .close):
                    if let err = consumeShutdownRelease(.linkClose(epoch: ep, linkID: id), idx: idx) { return err }
                default:
                    return "Shutdown multiset violated: Sender effect[\(idx)] emitted non-release effect \(effect)"
                }
            }

            switch effect {
            case let .requestPermission(ep):
                guard expectRequestPermissionEffect, ep == epoch else {
                    return "Sender effect[\(idx)]: unexpected .requestPermission(epoch: \(ep)) (expected=\(expectRequestPermissionEffect), ledgerEpoch=\(epoch))"
                }
                sawRequestPermissionEffect = true
                pendingPermissionEpoch = ep

            case let .checkPermissionStatus(ep):
                guard expectCheckPermissionStatusEffect, !sawCheckPermissionStatusEffect, ep == prevEpoch else {
                    return "Sender effect[\(idx)]: unexpected .checkPermissionStatus(epoch: \(ep)) (expected=\(expectCheckPermissionStatusEffect), prevEpoch=\(prevEpoch))"
                }
                sawCheckPermissionStatusEffect = true
                pendingPermissionEpoch = ep

            case let .start(ep, startSettings, startMuted):
                guard expectStartEffect, ep == expectedEffectEpoch else {
                    return "Sender effect[\(idx)]: unexpected .start(epoch: \(ep)) (expectedStart=\(expectStartEffect), expectedEpoch=\(expectedEffectEpoch))"
                }
                guard wanted, permission == .granted, foreground, !captureDeviceRunning else {
                    return "Sender effect[\(idx)]: .start emitted without wanted && granted && active (wanted=\(wanted), perm=\(permission), fg=\(foreground), running=\(captureDeviceRunning))"
                }
                guard startSettings == captureSettings else {
                    return "Sender effect[\(idx)]: .start used stale settings \(startSettings) != owned \(captureSettings)"
                }
                guard startMuted == muted else {
                    return "Sender effect[\(idx)]: .start used stale muted=\(startMuted) != owned \(muted)"
                }
                sawStartEffect = true
                pendingStartEpoch = ep
                captureDeviceRunning = true
                captureDeviceEpoch = ep
                captureDeviceMuted = startMuted
                captureDeviceSettings = startSettings

            case let .stop(ep):
                guard !sawStopEffect else {
                    return "Sender effect[\(idx)]: duplicate .stop(epoch: \(ep))"
                }
                guard wasWanted && ep == prevEpoch else {
                    return "Sender effect[\(idx)]: unexpected .stop(epoch: \(ep)) (wasWanted=\(wasWanted), prevEpoch=\(prevEpoch))"
                }
                sawStopEffect = true
                pendingPermissionEpoch = nil
                pendingStartEpoch = nil
                pendingRetryCaptureEpoch = nil
                captureDeviceRunning = false
                captureDeviceEpoch = nil
                captureDeviceMuted = nil
                captureDeviceSettings = nil

            case let .retryCapture(ep):
                guard expectedRetryCaptureAllowed && ep == expectedEffectEpoch else {
                    return "Sender effect[\(idx)]: unexpected .retryCapture(epoch: \(ep))"
                }
                pendingRetryCaptureEpoch = ep

            case let .mute(ep, m):
                guard wanted && captureDeviceRunning && captureDeviceEpoch == ep && ep == expectedEffectEpoch && m == muted else {
                    return "Sender effect[\(idx)]: unexpected .mute(epoch: \(ep), \(m))"
                }
                sawMuteEffect = true
                captureDeviceMuted = m

            case let .remoteMuteRequest(ep, linkID, reqMuted, obsRev):
                guard !expectedRemoteMuteRequests.isEmpty else {
                    return "Sender effect[\(idx)]: unexpected .remoteMuteRequest(epoch: \(ep), linkID: \(linkID), muted: \(reqMuted), rev: \(obsRev))"
                }
                let exp = expectedRemoteMuteRequests.removeFirst()
                guard exp.epoch == ep, exp.linkID == linkID, exp.muted == reqMuted, exp.observedMuteRev == obsRev else {
                    return "Sender effect[\(idx)]: .remoteMuteRequest mismatch got (\(ep), \(linkID), \(reqMuted), \(obsRev)) != expected \(exp)"
                }

            case let .applySettings(ep, newSettings):
                guard wanted && captureDeviceRunning && captureDeviceEpoch == ep && ep == expectedEffectEpoch && newSettings == captureSettings else {
                    return "Sender effect[\(idx)]: unexpected .applySettings(epoch: \(ep), \(newSettings))"
                }
                sawApplySettingsEffect = true
                captureDeviceSettings = newSettings

            case let .notify(msg):
                if !msg.isEmpty {
                    sawNotifyEffect = true
                }

            case let .arm(ep, alarm):
                if ep != expectedEffectEpoch {
                    return "Invariant (a): Sender effect[\(idx)] .arm(\(alarm.kind)) used wrong epoch \(ep) != \(expectedEffectEpoch)"
                }
                switch alarm.kind {
                case .retry, .open, .negotiation, .snapshot, .report, .audio, .verify:
                    break
                case .answer, .health, .sender, .drop, .outputRetry, .outputStop, .recheck, .muteConfirm:
                    return "Invariant (a): Sender effect[\(idx)] armed Receiver-only alarm \(alarm.kind)"
                }
                // Check no duplicate (kind, link) still scheduled without prior cancel.
                if let existing = scheduledAlarm(kind: alarm.kind, link: alarm.link) {
                    return "Invariant (a): Sender effect[\(idx)] armed duplicate (\(alarm.kind), \(String(describing: alarm.link))) without cancelling \(existing.alarm)"
                }
                // Validate deadline against qualifying events (catches postponement without progress & early-wake postponement!).
                let scope = AlarmScope(kind: alarm.kind, link: alarm.link)
                guard let permitted = allowedArms[scope], permitted.contains(alarm.dueMs) else {
                    return "Invariant (a/b): Sender effect[\(idx)] armed \(alarm.kind)(link: \(String(describing: alarm.link)), dueMs: \(alarm.dueMs)) without qualifying progress (allowed: \(String(describing: allowedArms[scope])))"
                }
                scheduledAlarms.append(ScheduledAlarmEntry(epoch: ep, alarm: alarm))

            case let .cancel(ep, alarm):
                guard ep == expectedEffectEpoch else {
                    return "Invariant (a): Sender effect[\(idx)] .cancel(\(alarm.kind)) used wrong epoch \(ep) != \(expectedEffectEpoch)"
                }
                guard removeScheduled(epoch: ep, alarm: alarm) else {
                    return "Invariant (a): Sender effect[\(idx)] cancelled alarm \(alarm) that was not scheduled in ledger"
                }

            case let .link(ep, id, linkEffect):
                guard ep == expectedEffectEpoch else {
                    return "Sender effect[\(idx)]: .link(\(linkEffect)) used wrong epoch \(ep) != \(expectedEffectEpoch)"
                }
                switch linkEffect {
                case let .open(device, revision):
                    guard expectedOpenAllowed, !haltMustOccur, wanted, staged == nil, revision == credential else {
                        return "Invariant (a/c): Sender effect[\(idx)] emitted unauthorized .open(id: \(id), rev: \(revision))"
                    }
                    expectedOpenAllowed = false
                    newlyOpenedLinkID = id
                    var s = LinkLedger(id: id, revision: revision, phase: .opening)
                    s.outstandingOp = .open(epoch: ep, device: device, revision: revision)
                    staged = s
                    allowArm(.open, id, dueMs: satAdd(nowMs, Timing.senderOpenTimeoutMs))

                case let .create(boundary):
                    guard let exp = expectedCreateAllowed, exp.id == id, exp.boundary == boundary, var s = staged, s.id == id else {
                        return "Sender effect[\(idx)]: unexpected .create on \(id)"
                    }
                    expectedCreateAllowed = nil
                    s.outstandingOp = .create(epoch: ep, boundary: boundary)
                    staged = s

                case .prepare:
                    guard expectedPrepareAllowed == id, var s = staged, s.id == id else {
                        return "Sender effect[\(idx)]: unexpected .prepare on \(id)"
                    }
                    expectedPrepareAllowed = nil
                    s.outstandingOp = .prepare(epoch: ep)
                    staged = s

                case let .negotiate(session, offer):
                    guard expectedNegotiateAllowed == id, var s = staged, s.id == id else {
                        return "Sender effect[\(idx)]: unexpected .negotiate on \(id)"
                    }
                    expectedNegotiateAllowed = nil
                    s.outstandingOp = .negotiate(epoch: ep, session: session, offer: offer)
                    staged = s

                case let .applyAnswer(answer):
                    guard expectedApplyAnswerAllowed == id, var s = staged, s.id == id else {
                        return "Sender effect[\(idx)]: unexpected .applyAnswer on \(id)"
                    }
                    expectedApplyAnswerAllowed = nil
                    s.outstandingOp = .applyAnswer(epoch: ep, answer: answer)
                    staged = s

                case let .gate(open):
                    if open {
                        guard wanted && !haltMustOccur else {
                            return "Invariant (c): Sender effect[\(idx)] opened gate on \(id) while not wanted"
                        }
                        guard let slot = linkLedger(for: id) ?? closingLinkSnapshots[id] else {
                            return "Invariant (c): Sender effect[\(idx)] opened gate on unknown link \(id)"
                        }
                        guard slot.isLedgerVerified else {
                            return "Invariant (c): Sender effect[\(idx)] opened gate on unverified/path-uncertain link \(id)"
                        }
                        guard slot.revision == credential else {
                            return "Invariant (c): Sender effect[\(idx)] opened gate on revoked/stale-revision link \(id)"
                        }
                        if openGates.contains(id) {
                            return "Invariant (c): Sender effect[\(idx)] emitted duplicate .gate(true) on \(id)"
                        }
                        openGates.insert(id)
                    } else {
                        openGates.remove(id)
                    }

                case let .send(control):
                    switch control {
                    case let .state(seq, _, sentCapture, sentMuted, sentMuteRev):
                        let expectedWireCapture = LedgerCaptureTable.wireName(for: capture)
                        if sentCapture != expectedWireCapture {
                            return "Sender effect[\(idx)]: state capture '\(sentCapture)' != ledger wireName '\(expectedWireCapture)'"
                        }
                        if sentMuted != muted {
                            return "Sender effect[\(idx)]: state muted \(sentMuted) != ledger muted \(muted)"
                        }
                        if sentMuteRev != muteRevision {
                            return "Sender effect[\(idx)]: state muteRev \(sentMuteRev) != ledger muteRevision \(muteRevision)"
                        }
                        if let expectedInit = expectedInitialMonitorStateSeq[id] {
                            guard seq == expectedInit else {
                                return "Sender effect[\(idx)]: initial monitor state seq \(seq) != expected \(expectedInit)"
                            }
                            expectedInitialMonitorStateSeq.removeValue(forKey: id)
                        } else {
                            let isAct = (active?.id == id)
                            if var slot = isAct ? active : staged, slot.id == id {
                                if seq != slot.sentSeq &+ 1 {
                                    return "Sender effect[\(idx)]: state seq \(seq) != expected \(slot.sentSeq &+ 1)"
                                }
                                slot.sentSeq = seq
                                slot.sentAt[seq] = nowMs
                                slot.pruneSentAt(nowMs: nowMs)
                                if captureModeTransitionedThisStep || (recoveryEnteredThisStep && isAct) {
                                    slot.proofFloor = seq
                                }
                                if isAct { active = slot } else { staged = slot }
                            } else if var closing = closingLinkSnapshots[id] {
                                if seq != closing.sentSeq &+ 1 {
                                    return "Sender effect[\(idx)]: closing link state seq \(seq) != expected \(closing.sentSeq &+ 1)"
                                }
                                closing.sentSeq = seq
                                closingLinkSnapshots[id] = closing
                            }
                        }
                    case .bye:
                        break
                    case .health, .ping, .pong, .muteRequest:
                        return "Sender effect[\(idx)]: invalid control \(control) emitted by Sender"
                    }

                case .recheckBoundary:
                    guard expectedRecheckIDs.remove(id) != nil else {
                        return "Sender effect[\(idx)]: unexpected or duplicate .recheckBoundary on \(id)"
                    }
                    if openGates.contains(id) {
                        return "Sender effect[\(idx)]: .recheckBoundary emitted on \(id) before closing gate"
                    }

                case .close:
                    guard closedInEffectsThisStep.insert(id).inserted else {
                        return "Sender effect[\(idx)]: duplicate .close on link \(id)"
                    }
                    // Closing must gate off and cancel all scoped timers FIRST!
                    if openGates.contains(id) {
                        return "Invariant (c): Sender effect[\(idx)] emitted .close on \(id) while gate was still open"
                    }
                    if scheduledAlarms.contains(where: { $0.alarm.link == id }) {
                        return "Invariant (a): Sender effect[\(idx)] emitted .close on \(id) while scoped alarms remained armed"
                    }
                    if active?.id == id { active = nil }
                    if staged?.id == id { staged = nil }
                    closingLinkSnapshots.removeValue(forKey: id)
                    _ = closedLinksInEvent.remove(id)

                case .answer:
                    return "Sender effect[\(idx)]: Receiver-only .answer emitted by Sender"
                }

            case .reply, .route, .listen, .cancelPairing, .output:
                return "Sender effect[\(idx)]: Receiver-only effect \(effect) emitted by Sender"
            }
        }

        // Handle authorized halt completion in ledger.
        let afterState = after.state
        if haltMustOccur {
            if !sawStopEffect {
                return "Sender halt (\(haltReasonLabel)) did not emit .stop(\(prevEpoch))"
            }
            if haltRequiresMessage && (!sawNotifyEffect || afterState.message == nil || afterState.message?.isEmpty == true) {
                return "Sender halt (\(haltReasonLabel)) did not emit a reason message"
            }
            wanted = false
            captureStarted = false
            permission = haltPermissionResult
            pinnedRevision = nil
            seeking = false
            everConnected = false
            hasBegunSeeking = false
            advisoryRetry = false
            refusals.removeAll()
            active = nil
            staged = nil
            epoch &+= 1
            lastHaltCause = haltReasonLabel
            expectedTerminalReason = haltExpectedTerminalReason
            switch event {
            case .capture, .permission:
                // Terminal capture and permissionDenied preserve capture state in SenderMachine.
                break
            default:
                capture = .off
            }
        } else {
            if expectRequestPermissionEffect && !sawRequestPermissionEffect {
                return "Sender accepted .start but did not emit .requestPermission effect"
            }
            if expectCheckPermissionStatusEffect && !sawCheckPermissionStatusEffect {
                return "Sender activated while permission pending without emitting .checkPermissionStatus(\(prevEpoch))"
            }
            if expectStartEffect && !sawStartEffect {
                return "Sender became wanted+granted+active but did not emit .start effect"
            }
        }
        if enteringShutdown {
            if !expectedShutdownReleases.isEmpty {
                return "Shutdown multiset violated: Sender omitted expected release(s) \(expectedShutdownReleases)"
            }
            if !wasWanted {
                if !effects.isEmpty {
                    return "Sender .shutdown while already stopped emitted unexpected effects \(effects)"
                }
                permission = .undetermined
                captureStarted = false
                epoch &+= 1
            }
            isShutdown = true
        }
        if expectMuteEffect && !sawMuteEffect {
            return "Sender mute changed while capture running without emitting .mute(\(expectedEffectEpoch), \(muted))"
        }
        if !expectedRemoteMuteRequests.isEmpty {
            return "Sender validated remote mute request(s) without emitting .remoteMuteRequest: \(expectedRemoteMuteRequests)"
        }
        if expectApplySettingsEffect && !sawApplySettingsEffect {
            return "Sender settings changed while capture running without emitting .applySettings(\(expectedEffectEpoch), \(captureSettings))"
        }

        // ---- 3. Detect SPURIOUS HALT or missing halt ----
        if wasWanted && !afterState.wanted {
            if !haltAuthorized {
                return "Invariant (a): Spurious Sender halt on \(event) without an expected halt cause (message=\(String(describing: afterState.message)))"
            }
        }
        if wanted != afterState.wanted {
            return "Sender wanted mismatch: ledger=\(wanted), machine=\(afterState.wanted)"
        }
        if epoch != afterState.epoch {
            return "Sender epoch mismatch: ledger=\(epoch), machine=\(afterState.epoch)"
        }
        if isShutdown != afterState.isShutdown {
            return "Sender isShutdown mismatch: ledger=\(isShutdown), machine=\(afterState.isShutdown)"
        }
        if enteringShutdown {
            shutdownSnapshot = afterState
            shutdownTerminalReason = after.terminalReason
        }
        if wanted {
            if after.terminalReason != nil {
                return "Sender terminalReason must be nil while wanted (got \(String(describing: after.terminalReason)))"
            }
        }
        if after.terminalReason != expectedTerminalReason {
            return "Sender terminalReason mismatch: ledger=\(String(describing: expectedTerminalReason)), machine=\(String(describing: after.terminalReason))"
        }
        if permission != afterState.permission {
            return "Sender permission mismatch: ledger=\(permission), machine=\(afterState.permission)"
        }
        if captureStarted != afterState.captureStarted {
            return "Sender captureStarted mismatch: ledger=\(captureStarted), machine=\(afterState.captureStarted)"
        }
        if captureDeviceRunning != captureStarted {
            return "Sender captureDeviceRunning (\(captureDeviceRunning)) != captureStarted (\(captureStarted))"
        }
        if muted != afterState.muted {
            return "Sender muted mismatch: ledger=\(muted), machine=\(afterState.muted)"
        }
        if captureSettings != afterState.captureSettings {
            return "Sender captureSettings mismatch: ledger=\(captureSettings), machine=\(afterState.captureSettings)"
        }
        if captureDeviceRunning {
            if afterState.muted && captureDeviceMuted != true {
                return "Mute invariant violated: machine says muted but capture device is unmuted"
            }
            if captureDeviceMuted != afterState.muted {
                return "Capture device muted (\(String(describing: captureDeviceMuted))) != machine muted (\(afterState.muted))"
            }
            if captureDeviceSettings != afterState.captureSettings {
                return "Capture device settings (\(String(describing: captureDeviceSettings))) != machine settings (\(afterState.captureSettings))"
            }
        }

        // ---- 4. Exact alarm ledger equality (catches state-only alarms without emitted .arm!) ----
        let ledgerAlarmSet = Set(scheduledAlarms.map(\.alarm))
        if ledgerAlarmSet != afterState.alarms {
            return "Invariant (a): Sender scheduled alarm ledger (\(ledgerAlarmSet)) != machine state.alarms (\(afterState.alarms))"
        }
        if scheduledAlarms.count != ledgerAlarmSet.count {
            return "Invariant (a): Duplicate alarms in Sender scheduled ledger"
        }

        // ---- 5. Stopped/halted hygiene ----
        if !wanted {
            if afterState.active != nil || afterState.staged != nil {
                return "Invariant (a): Sender halted/stopped with live link slot(s)"
            }
            if !scheduledAlarms.isEmpty {
                return "Invariant (a): Sender halted/stopped with leaked scheduled alarms: \(scheduledAlarms)"
            }
            if !openGates.isEmpty {
                return "Invariant (c): Sender halted/stopped with open gates: \(openGates)"
            }
            return nil
        }

        // ---- 6. Verify expected link creation / outstanding ops ----
        if expectedOpenAllowed {
            return "Invariant (a): Sender entered seeking/retry without emitting .open"
        }
        if let expCreate = expectedCreateAllowed {
            return "Invariant (a): Sender completed .opened on \(expCreate.id) without emitting .create"
        }
        if let expPrep = expectedPrepareAllowed {
            return "Invariant (a): Sender completed .created on \(expPrep) without emitting .prepare"
        }
        if let expNeg = expectedNegotiateAllowed {
            return "Invariant (a): Sender completed .prepared on \(expNeg) without emitting .negotiate"
        }
        if let expApp = expectedApplyAnswerAllowed {
            return "Invariant (a): Sender completed .negotiated on \(expApp) without emitting .applyAnswer"
        }
        if !expectedRecheckIDs.isEmpty {
            return "Sender failed to emit .recheckBoundary for surviving link(s) \(expectedRecheckIDs) on .pathChanged"
        }

        // ---- 7. Verify active / staged identity, alarms, deadlines, health & gates ----
        if afterState.active?.id != active?.id {
            return "Sender active link ID mismatch: ledger=\(String(describing: active?.id)), machine=\(String(describing: afterState.active?.id))"
        }
        if afterState.staged?.id != staged?.id {
            return "Sender staged link ID mismatch: ledger=\(String(describing: staged?.id)), machine=\(String(describing: afterState.staged?.id))"
        }
        if let a = active?.id, let s = staged?.id, a == s {
            return "Invariant (a): Sender active and staged share identical ID \(a)"
        }

        // Alarm scope hygiene against ledger active/staged.
        for entry in scheduledAlarms {
            switch entry.alarm.kind {
            case .retry:
                if entry.alarm.link != nil {
                    return "Invariant (a): Sender .retry alarm has non-nil link"
                }
            case .open, .negotiation, .verify:
                guard let link = entry.alarm.link, link == staged?.id else {
                    return "Invariant (a): Sender \(entry.alarm.kind) alarm not scoped to staged link"
                }
            case .snapshot, .report, .audio:
                guard let link = entry.alarm.link, (link == active?.id || link == staged?.id) else {
                    return "Invariant (a): Sender orphan alarm \(entry.alarm)"
                }
            case .answer, .health, .sender, .drop, .outputRetry, .outputStop, .recheck, .muteConfirm:
                return "Invariant (a): Receiver-only alarm \(entry.alarm.kind) on Sender"
            }
        }

        // Invariant (a) on staged B (using scheduledAlarms, not machine.state.alarms!).
        if let s = staged {
            if s.revision != credential {
                return "Invariant (c): Sender staged link revision != active credential"
            }
            if let afterStaged = afterState.staged, afterStaged.phase != s.phase {
                return "Sender staged phase mismatch: ledger=\(s.phase), machine=\(afterStaged.phase)"
            }
            switch s.phase {
            case .opening:
                if scheduledAlarm(kind: .open, link: s.id) == nil {
                    return "Invariant (a): Sender staged B in .opening lacks scheduled .open alarm"
                }
                if case .open = s.outstandingOp {} else {
                    return "Invariant (a): Sender staged B in .opening lacks outstanding .open effect"
                }
            case .creating:
                if scheduledAlarm(kind: .negotiation, link: s.id) == nil {
                    return "Invariant (a): Sender staged B in .creating lacks scheduled .negotiation alarm"
                }
                if case .create = s.outstandingOp {} else {
                    return "Invariant (a): Sender staged B in .creating lacks outstanding .create effect"
                }
            case .preparing:
                if scheduledAlarm(kind: .negotiation, link: s.id) == nil {
                    return "Invariant (a): Sender staged B in .preparing lacks scheduled .negotiation alarm"
                }
                if case .prepare = s.outstandingOp {} else {
                    return "Invariant (a): Sender staged B in .preparing lacks outstanding .prepare effect"
                }
            case .negotiating:
                if scheduledAlarm(kind: .negotiation, link: s.id) == nil {
                    return "Invariant (a): Sender staged B in .negotiating lacks scheduled .negotiation alarm"
                }
                if case .negotiate = s.outstandingOp {} else {
                    return "Invariant (a): Sender staged B in .negotiating lacks outstanding .negotiate effect"
                }
            case .applying:
                if scheduledAlarm(kind: .negotiation, link: s.id) == nil {
                    return "Invariant (a): Sender staged B in .applying lacks scheduled .negotiation alarm"
                }
                if case .applyAnswer = s.outstandingOp {} else {
                    return "Invariant (a): Sender staged B in .applying lacks outstanding .applyAnswer effect"
                }
            case .verifying:
                if scheduledAlarm(kind: .verify, link: s.id) == nil {
                    return "Invariant (a): Sender staged B in .verifying lacks scheduled .verify alarm"
                }
            case .answering, .receiving, .paused, .stalled:
                return "Invariant (a): Sender staged B in invalid phase \(s.phase)"
            }
            if let afterStaged = afterState.staged {
                if afterStaged.seen != s.seenSeq {
                    return "Invariant (b): Sender staged B seen (\(afterStaged.seen)) != ledger (\(s.seenSeq))"
                }
                if afterStaged.rx != s.rx || afterStaged.output != s.outputAvailable || afterStaged.chosen != s.lastSelectedFlag {
                    return "Invariant (b): Sender staged B health fields (rx=\(afterStaged.rx), output=\(afterStaged.output), chosen=\(afterStaged.chosen)) != ledger (rx=\(s.rx), output=\(s.outputAvailable), chosen=\(s.lastSelectedFlag))"
                }
            }
        }

        // Invariant (a) & (b) on active A (computed strictly from ledger!).
        if let a = active, let afterActive = afterState.active {
            if !a.committed || !a.monitoring {
                return "Invariant (a): Sender active A must be committed and monitoring"
            }
            if a.revision != credential {
                return "Invariant (c): Sender active A revision != active credential"
            }
            if afterActive.healthy != a.healthy {
                return "Invariant (b): Sender active A healthy (\(afterActive.healthy)) != ledger eligibility (\(a.healthy))"
            }
            if after.isConnected != (wanted && a.healthy) {
                return "Invariant (b): Sender isConnected (\(after.isConnected)) != ledger (\(wanted && a.healthy))"
            }
            if a.healthy {
                if !a.isLedgerVerified {
                    return "Invariant (c): Sender active A healthy while unverified in ledger"
                }
                guard let reportEntry = scheduledAlarm(kind: .report, link: a.id) else {
                    return "Invariant (a): Healthy Sender active A lacks scheduled .report watchdog"
                }
                guard let lastSel = a.lastSelectedHealthMs else {
                    return "Invariant (b): Healthy Sender active A has no qualifying selected health in ledger"
                }
                let maxReportDue = satAdd(lastSel, Timing.senderReportDeadlineMs)
                if reportEntry.alarm.dueMs > maxReportDue {
                    return "Invariant (b): Sender active A .report dueMs (\(reportEntry.alarm.dueMs)) exceeds last qualifying selected health (\(lastSel)) + \(Timing.senderReportDeadlineMs) ms"
                }
                switch LedgerCaptureTable.classify(capture) {
                case .running:
                    guard let audioEntry = scheduledAlarm(kind: .audio, link: a.id) else {
                        return "Invariant (a): Healthy running Sender active A lacks scheduled .audio watchdog"
                    }
                    guard let audioAnchor = a.lastAudioWatchdogAnchorMs else {
                        return "Invariant (b): Healthy running Sender active A lacks audio progress/resume anchor in ledger"
                    }
                    let maxAudioDue = satAdd(audioAnchor, Timing.senderAudioDeadlineMs)
                    if audioEntry.alarm.dueMs > maxAudioDue {
                        return "Invariant (b): Sender active A .audio dueMs (\(audioEntry.alarm.dueMs)) exceeds last qualifying audio anchor (\(audioAnchor)) + \(Timing.senderAudioDeadlineMs) ms"
                    }
                case .knownPause:
                    if scheduledAlarm(kind: .audio, link: a.id) != nil {
                        return "Invariant (a): Paused Sender active A still has scheduled .audio watchdog"
                    }
                    if afterActive.phase != .paused {
                        return "Invariant (a/b): Healthy paused Sender active A has phase \(afterActive.phase) != .paused"
                    }
                case .terminal:
                    return "Invariant (a): Sender active A remained healthy under terminal capture \(LedgerCaptureTable.wireName(for: capture))"
                }
            } else {
                if !seeking {
                    let hasReport = scheduledAlarm(kind: .report, link: a.id) != nil
                    let hasAudio = LedgerCaptureTable.isRunning(capture) && (scheduledAlarm(kind: .audio, link: a.id) != nil)
                    if !hasReport && !hasAudio {
                        return "Invariant (a): Unhealthy non-seeking Sender active A has no scheduled watchdog to trigger recovery"
                    }
                } else if staged == nil && scheduledAlarm(kind: .retry, link: nil) == nil {
                    return "Invariant (a): Seeking Sender has neither staged B nor scheduled .retry alarm"
                }
            }
        } else if seeking {
            if staged == nil && scheduledAlarm(kind: .retry, link: nil) == nil {
                return "Invariant (a): Seeking Sender with no active link has neither staged B nor scheduled .retry alarm"
            }
        }

        if after.isSeeking != (wanted && seeking) {
            return "Sender isSeeking (\(after.isSeeking)) != ledger (\(wanted && seeking))"
        }

        // Independent visible status check.
        let expectedConnectionStatus: SenderConnectionStatus = {
            guard wanted else { return .stopped }
            if !captureStarted {
                if permission == .pending { return .waitingForPermission }
                if permission == .granted && !foreground { return .waitingForActivation }
            }
            if active?.healthy == true { return .connected }
            if staged?.phase == .verifying { return .verifying }
            return everConnected ? .recovering : .connecting
        }()
        if after.connectionStatus != expectedConnectionStatus {
            return "Sender connectionStatus (\(after.connectionStatus)) != ledger expected \(expectedConnectionStatus)"
        }
        if expectedConnectionStatus == .waitingForPermission {
            if after.connectionStatus.displayText != "Waiting for microphone permission" {
                return "Sender waitingForPermission displayText mismatch: \(after.connectionStatus.displayText)"
            }
        } else if expectedConnectionStatus == .waitingForActivation {
            if after.connectionStatus.displayText != "Open SkyMic to start the microphone" {
                return "Sender waitingForActivation displayText mismatch: \(after.connectionStatus.displayText)"
            }
        }

        // Independent capture `isSending(at: nowMs)` verification (catches stale audio progress!).
        let expectedSending: Bool = {
            guard wanted,
                  LedgerCaptureTable.isRunning(capture),
                  !muted,
                  let a = active,
                  a.healthy,
                  a.isLedgerVerified,
                  a.revision == credential,
                  openGates.contains(a.id),
                  a.lastSelectedFlag,
                  a.outputAvailable,
                  let lastAudio = a.lastAudioAdvanceMs,
                  nowMs >= lastAudio,
                  (nowMs - lastAudio) <= Timing.senderSendingIndicatorMaxAudioAgeMs
            else { return false }
            return true
        }()
        if after.isSending(at: nowMs) != expectedSending {
            return "Invariant (b/c): Sender isSending(at: \(nowMs)) == \(after.isSending(at: nowMs)) != ledger expected \(expectedSending)"
        }

        // Invariant (c): openGates matches exact set of ledger-verified live links with active credential.
        var expectedGates: Set<UUID> = []
        if let a = active, a.isLedgerVerified, a.revision == credential {
            expectedGates.insert(a.id)
        }
        if let s = staged, s.isLedgerVerified, s.revision == credential {
            expectedGates.insert(s.id)
        }
        if openGates != expectedGates {
            return "Invariant (c): Sender openGates (\(openGates)) != ledger-verified live links (\(expectedGates))"
        }

        // immediate revocation halt proof invariant: while a refusal streak is running and no link is verified,
        // no microphone gate may be open and isSending must be false (zero audio can be sent).
        if !refusals.isEmpty && expectedGates.isEmpty {
            if !openGates.isEmpty {
                return "Revocation refusal invariant violated: open gate(s) \(openGates) during refusal streak with no verified link"
            }
            if after.isSending(at: nowMs) {
                return "Revocation refusal invariant violated: isSending == true during refusal streak with no verified link"
            }
        }

        _ = newlyOpenedLinkID
        _ = promotedWinnerID
        return nil
    }
}

// MARK: - Independent Ledger-Based Receiver Invariant Checker
//
// Maintains its own complete ledger strictly from the event history and emitted effects —
// never relying on `before.state` or trusting the machine's own `chosen`, `routedLinkID`,
// `lastSnapshot`, `lastAudio`, or `controlDelayedLinks`.
// Enforces:
//   (a) Alarm & effect fidelity: scheduled `.arm`/`.cancel` effects match `after.state.alarms`
//       exactly; every live link has an armed removal/watchdog alarm; no deadline is postponed
//       without qualifying progress; early wakes preserve the exact deadline; outstanding
//       `.create`/`.answer`/`.listen`/`.output` effects match lifecycle state.
//   (c) Independent route & paused-selection eligibility: a route exists ONLY while awake,
//       verified with current post-pathChanged evidence, current credential, running capture,
//       fresh post-verification audio advance, and armed `.audio` watchdog within 1,500 ms.
//       Paused selection exists ONLY with a current verified known-pause snapshot received AFTER
//       the latest verification (never stale pre-pathChanged / pre-verification-loss / unverified
//       pause proof!) and armed `.sender` watchdog within 3,000 ms.
//   (d) Every `.send(.health)` effect is validated in exact emission order against the independent
//       choice & route at that exact effect index (catching wrong-then-right health and health-before-route),
//       and every selection change is published at once.

struct ReceiverInvariantChecker: Sendable {
    struct LinkLedger: Sendable {
        let id: UUID
        let peer: DeviceID
        let revision: UUID
        let session: UUID
        let boundary: LinkBoundary
        var ticket: UUID?
        var phase: Slot.Phase
        var committed: Bool = false
        var ice: Bool = false
        var dtls: Bool = false
        var selected: LinkBoundary? = nil
        var pathUncertain: Bool = false
        var everVerified: Bool = false
        var channelOpen: Bool = false
        var monitoring: Bool = false
        var capture: String? = nil
        var muted: Bool = false
        var muteRevision: UInt64 = 0
        var lastSnapshotMs: UInt64? = nil
        var muteUnconfirmed: Bool = false
        var seenSeq: UInt64 = 0
        var sentSeq: UInt64 = 0
        var ack: UInt64 = 0
        var sentHealthAt: [UInt64: UInt64] = [:]
        var rx: UInt64 = 0
        var baseline: UInt64 = 0
        /// Independent timestamp of the last fresh post-verification audio advance beyond baseline while running.
        var lastQualifyingAudioMs: UInt64? = nil
        /// Independent timestamp of the last verified known-pause snapshot (cleared on any verification loss,
        /// path change, unverified snapshot, running snapshot, or control stall).
        var verifiedPauseProofAt: UInt64? = nil
        /// Independent control-delayed flag.
        var controlDelayed: Bool = false
        /// Independent stall cause when `phase == .stalled`.
        var stallCause: ReceiverStallCause? = nil

        var outstandingCreate: Bool = false
        var peerCreated: Bool = false
        var outstandingAnswer: Bool = false
        var outstandingAnswerReply: Bool = false

        var isLedgerVerified: Bool {
            guard committed, ice, dtls, !pathUncertain, let selected else { return false }
            return selected == boundary
        }

        var hasBoundaryMismatch: Bool {
            guard let selected else { return false }
            return selected != boundary
        }

        func isLiveReturnPath(nowMs: UInt64) -> Bool {
            guard ack > 0, let sentAt = sentHealthAt[ack], nowMs >= sentAt else { return false }
            return (nowMs - sentAt) <= Timing.receiverRaceHealthAckMaxAgeMs
        }

        mutating func pruneSentHealth(nowMs: UInt64) {
            sentHealthAt = sentHealthAt.filter { _, sentAt in
                nowMs >= sentAt && (nowMs - sentAt) <= Timing.receiverRaceHealthAckMaxAgeMs
            }
        }
    }

    // Independent ledger state.
    private(set) var epoch: UInt64 = 0
    private(set) var asleep: Bool = false
    private(set) var credential: UUID? = nil
    private(set) var listenerToken: UInt64 = 0
    private(set) var outstandingListen: (token: UInt64, port: UInt16)? = nil
    private(set) var listenerState: ListenerState = .stopped
    private(set) var outputToken: UInt64 = 0
    private(set) var outstandingOutputOpen: UInt64? = nil
    private(set) var outputState: OutputState = .stopped
    private(set) var blackHolePresent: Bool? = nil
    private(set) var trackedRoute: UUID? = nil
    private(set) var isShutdown: Bool = false
    private(set) var shutdownSnapshot: MachineState? = nil

    private(set) var scheduledAlarms: [ScheduledAlarmEntry] = []
    private(set) var active: LinkLedger? = nil
    private(set) var staged: LinkLedger? = nil
    private(set) var lastPublishedSelected: [UUID: Bool] = [:]
    private(set) var repliedTickets: Set<UUID> = []
    private(set) var pendingMuteRequest: ReceiverPendingMuteRequest? = nil
    private(set) var lastMuteError: ReceiverMuteError? = nil
    private(set) var lastSentMuteRequestID: [UUID: UInt64] = [:]

    func scheduledAlarm(kind: TimerKind, link: UUID?) -> ScheduledAlarmEntry? {
        scheduledAlarms.first { $0.alarm.kind == kind && $0.alarm.link == link }
    }

    private mutating func removeScheduled(epoch ep: UInt64, alarm: Alarm) -> Bool {
        if let idx = scheduledAlarms.firstIndex(where: { $0.epoch == ep && $0.alarm == alarm }) {
            scheduledAlarms.remove(at: idx)
            return true
        }
        return false
    }

    private var hasCommittedLinksInLedger: Bool {
        (active?.committed == true) || (staged?.committed == true)
    }

    private func linkLedger(for id: UUID) -> LinkLedger? {
        if let a = active, a.id == id { return a }
        if let s = staged, s.id == id { return s }
        return nil
    }

    private func isBoundaryAvailableInLedger(_ boundary: LinkBoundary) -> Bool {
        guard !boundary.localAddress.isEmpty, !boundary.remoteAddress.isEmpty else { return false }
        guard case let .listening(address, index, _) = listenerState else { return false }
        return boundary.localAddress == address && boundary.localInterfaceIndex == index
    }

    private func isTimerGuardSatisfiedInLedger(_ alarm: Alarm) -> Bool {
        guard !asleep else { return false }
        switch alarm.kind {
        case .recheck:
            return alarm.link == nil
        case .answer:
            guard let id = alarm.link, let s = staged else { return false }
            return s.id == id && s.phase == .answering
        case .verify:
            guard let id = alarm.link, let s = staged else { return false }
            return s.id == id && s.committed
        case .health:
            guard let id = alarm.link, let slot = linkLedger(for: id) else { return false }
            return slot.channelOpen && slot.committed && slot.monitoring
        case .sender:
            guard let id = alarm.link, let slot = linkLedger(for: id) else { return false }
            return slot.monitoring
        case .audio:
            guard let id = alarm.link, let slot = linkLedger(for: id) else { return false }
            return slot.monitoring && LedgerCaptureTable.isWireRunning(slot.capture)
        case .drop:
            guard let id = alarm.link, let a = active else { return false }
            return a.id == id && a.phase == .stalled
        case .muteConfirm:
            guard let id = alarm.link, let a = active, a.id == id, pendingMuteRequest?.linkID == id else { return false }
            return a.phase != .stalled
        case .outputRetry:
            return alarm.link == nil && hasCommittedLinksInLedger && outputState != .running
        case .outputStop:
            return alarm.link == nil && !hasCommittedLinksInLedger
        case .retry, .open, .negotiation, .snapshot, .report:
            return false
        }
    }

    /// Independent real-selection predicate derived purely from the ledger.
    func isLinkSelectedInLedger(_ id: UUID) -> Bool {
        guard !asleep,
              let a = active,
              a.id == id,
              a.committed,
              a.monitoring,
              a.isLedgerVerified,
              let cred = credential,
              a.revision == cred
        else { return false }
        switch a.phase {
        case .receiving:
            return trackedRoute == id
                && LedgerCaptureTable.isWireRunning(a.capture)
                && a.lastQualifyingAudioMs != nil
        case .paused:
            return trackedRoute == nil
                && !a.controlDelayed
                && a.verifiedPauseProofAt != nil
                && LedgerCaptureTable.isWireKnownPause(a.capture)
        default:
            return false
        }
    }

    /// Static helper kept for callers inspecting a concrete ReceiverMachine (e.g. legacy tests).
    static func realSelected(_ slot: Slot, in receiver: ReceiverMachine) -> Bool {
        guard !receiver.state.asleep,
              receiver.state.active?.id == slot.id,
              slot.chosen,
              slot.isVerified,
              let activeRev = receiver.state.revision,
              slot.revision == activeRev
        else {
            return false
        }
        switch slot.phase {
        case .receiving:
            return receiver.routedLinkID == slot.id
        case .paused:
            return true
        default:
            return false
        }
    }

    /// Validates all Receiver invariants across one `step` transition using ONLY the independent ledger,
    /// the incoming event, every emitted effect in order, and the final observable machine state.
    mutating func check<R: InspectableReceiver>(
        event: Event,
        nowMs: UInt64,
        after: R,
        effects: [Effect]
    ) -> String? {
        if isShutdown {
            if !effects.isEmpty {
                return "Shutdown invariant violated: Receiver emitted \(effects) after terminal shutdown"
            }
            if let snap = shutdownSnapshot, after.state != snap {
                return "Shutdown invariant violated: Receiver mutated state after terminal shutdown"
            }
            if after.routedLinkID != nil {
                return "Shutdown invariant violated: Receiver routedLinkID non-nil after terminal shutdown"
            }
            return nil
        }

        let prevEpoch = epoch
        let wasAsleep = asleep
        var enteringShutdown = false
        var expectedShutdownReleases: [ReceiverShutdownRelease: Int] = [:]
        func addShutdownRelease(_ token: ReceiverShutdownRelease) {
            expectedShutdownReleases[token, default: 0] += 1
        }
        func consumeShutdownRelease(_ token: ReceiverShutdownRelease, idx: Int) -> String? {
            guard let count = expectedShutdownReleases[token], count > 0 else {
                return "Shutdown multiset violated: Receiver effect[\(idx)] emitted duplicate or unexpected release \(token)"
            }
            if count == 1 {
                expectedShutdownReleases.removeValue(forKey: token)
            } else {
                expectedShutdownReleases[token] = count - 1
            }
            return nil
        }

        var allowedArms: [AlarmScope: [UInt64]] = [:]
        @inline(__always)
        func allowArm(_ kind: TimerKind, _ link: UUID?, dueMs: UInt64) {
            allowedArms[AlarmScope(kind: kind, link: link), default: []].append(dueMs)
        }

        var expectListenRefresh = false
        var expectSleepListenStop = false
        var expectCancelPairing = false
        var expectCreateForID: UUID? = nil
        var expectAnswerForID: UUID? = nil
        var expectOutputOpenAllowed = false
        var expectOutputStopAllowed = false
        var expectedRecheckIDs: Set<UUID> = []
        var expectedMuteRequests: [(linkID: UUID, requestID: UInt64, desiredMuted: Bool, muteRev: UInt64)] = []

        // Track whether active A is entering `.paused` or `.receiving` freshly in THIS step
        // (for strict freshness checks at transition time!).
        var activeEnteredPausedThisStep = false
        var activeEnteredReceivingThisStep = false

        // Helpers that mirror link eligibility rules on our independent ledger.
        func ensureActiveRemovalInLedger() {
            guard var a = active else { return }
            switch a.phase {
            case .receiving, .paused:
                return
            case .stalled:
                if scheduledAlarm(kind: .drop, link: a.id) == nil {
                    allowArm(.drop, a.id, dueMs: satAdd(nowMs, Timing.receiverDropTimeoutMs))
                }
            case .verifying:
                let hasEffAudio = a.monitoring
                    && LedgerCaptureTable.isWireRunning(a.capture)
                    && scheduledAlarm(kind: .audio, link: a.id) != nil
                    && !audioCancelledThisStep.contains(a.id)
                let hasEffSender = a.monitoring
                    && !(a.isLedgerVerified && LedgerCaptureTable.isWireRunning(a.capture))
                    && scheduledAlarm(kind: .sender, link: a.id) != nil
                if !hasEffAudio && !hasEffSender {
                    a.phase = .stalled
                    if a.stallCause == nil { a.stallCause = .missingControl }
                    active = a
                    if pendingMuteRequest?.linkID == a.id {
                        pendingMuteRequest = nil
                    }
                    if scheduledAlarm(kind: .drop, link: a.id) == nil {
                        allowArm(.drop, a.id, dueMs: satAdd(nowMs, Timing.receiverDropTimeoutMs))
                    }
                }
            default:
                return
            }
        }

        var audioCancelledThisStep: Set<UUID> = []

        func evaluatePausedSelectionInLedger(id: UUID, isActive: Bool) {
            guard var slot = isActive ? active : staged,
                  slot.id == id,
                  slot.committed,
                  slot.monitoring,
                  slot.isLedgerVerified,
                  let cred = credential,
                  slot.revision == cred,
                  !slot.controlDelayed,
                  LedgerCaptureTable.isWireKnownPause(slot.capture),
                  let proofAt = slot.verifiedPauseProofAt,
                  nowMs >= proofAt,
                  (nowMs - proofAt) < Timing.receiverSnapshotMaxAgeMs
            else { return }

            if isActive {
                if slot.phase != .paused {
                    activeEnteredPausedThisStep = true
                }
                slot.phase = .paused
                slot.stallCause = nil
                active = slot
                if let s = staged, slot.isLiveReturnPath(nowMs: nowMs) {
                    removeLinkInLedger(id: s.id)
                }
            } else {
                if active == nil {
                    activeEnteredPausedThisStep = true
                    slot.phase = .paused
                    slot.stallCause = nil
                    lastMuteError = nil
                    active = slot
                    staged = nil
                } else {
                    slot.phase = .paused
                    staged = slot
                }
            }
        }

        func startMonitoringInLedger(id: UUID, isActive: Bool) {
            guard var slot = isActive ? active : staged, slot.id == id else { return }
            slot.monitoring = true
            slot.baseline = slot.rx
            if isActive { active = slot } else { staged = slot }
            allowArm(.health, id, dueMs: satAdd(nowMs, Timing.receiverHealthIntervalMs))
            allowArm(.sender, id, dueMs: satAdd(nowMs, Timing.receiverSenderDeadlineMs))
            if LedgerCaptureTable.isWireRunning(slot.capture) {
                if scheduledAlarm(kind: .audio, link: id) == nil {
                    allowArm(.audio, id, dueMs: satAdd(nowMs, Timing.receiverAudioDeadlineMs))
                }
            } else if LedgerCaptureTable.isWireKnownPause(slot.capture) {
                evaluatePausedSelectionInLedger(id: id, isActive: isActive)
            }
        }

        func removeLinkInLedger(id: UUID) {
            let hadCommittedBefore = hasCommittedLinksInLedger
            let removingActive: Bool
            if active?.id == id {
                removingActive = true
                active = nil
                lastMuteError = nil
            } else if staged?.id == id {
                removingActive = false
                staged = nil
            } else {
                return
            }

            lastSentMuteRequestID.removeValue(forKey: id)
            if pendingMuteRequest?.linkID == id {
                pendingMuteRequest = nil
            }

            if removingActive, let s = staged {
                evaluatePausedSelectionInLedger(id: s.id, isActive: false)
            }

            if hadCommittedBefore && !hasCommittedLinksInLedger {
                if outstandingOutputOpen != nil {
                    expectOutputStopAllowed = true
                }
                if !asleep && outputState != .stopped && outstandingOutputOpen == nil {
                    if scheduledAlarm(kind: .outputStop, link: nil) == nil {
                        allowArm(.outputStop, nil, dueMs: satAdd(nowMs, Timing.receiverOutputStopDelayMs))
                    }
                }
            }
        }

        // ---- 1. Apply incoming event to independent ledger ----
        switch event {
        case .shutdown:
            enteringShutdown = true
            // Build expected release multiset strictly from pre-shutdown resource inventory.
            addShutdownRelease(.cancelPairing)
            addShutdownRelease(.stopListener)
            addShutdownRelease(.stopOutput)
            if let rID = trackedRoute {
                addShutdownRelease(.detachRoute(linkID: rID))
            }
            for slot in [active, staged].compactMap({ $0 }) {
                addShutdownRelease(.linkClose(epoch: prevEpoch, linkID: slot.id))
                if slot.channelOpen && slot.committed {
                    addShutdownRelease(.linkBye(epoch: prevEpoch, linkID: slot.id, reason: "close"))
                }
                // Only an unanswered answering-phase ticket gets a .close refusal; committed answers awaiting
                // write completion MUST NOT receive a second ticket reply!
                if slot.phase == .answering, let ticket = slot.ticket {
                    addShutdownRelease(.ticketCloseRefusal(linkID: slot.id, ticket: ticket))
                }
            }
            for entry in scheduledAlarms {
                addShutdownRelease(.cancelAlarm(epoch: entry.epoch, alarm: entry.alarm))
            }
            expectCancelPairing = true
            expectSleepListenStop = true
            expectOutputStopAllowed = true
            active = nil
            staged = nil
            pendingMuteRequest = nil
            lastMuteError = nil
            lastSentMuteRequestID.removeAll()

        case .boot:
            if !asleep {
                expectListenRefresh = true
                allowArm(.recheck, nil, dueMs: satAdd(nowMs, Timing.receiverRecheckIntervalMs))
            }

        case .wake:
            asleep = false
            if blackHolePresent == false && !hasCommittedLinksInLedger && outputState != .running {
                outputState = .deviceMissing
            }
            expectListenRefresh = true
            allowArm(.recheck, nil, dueMs: satAdd(nowMs, Timing.receiverRecheckIntervalMs))

        case .sleep:
            if !asleep {
                asleep = true
                expectSleepListenStop = true
                expectOutputStopAllowed = true
                active = nil
                staged = nil
                pendingMuteRequest = nil
                lastMuteError = nil
                lastSentMuteRequestID.removeAll()
            }

        case .pathChanged:
            if !asleep {
                if var a = active {
                    a.selected = nil
                    a.pathUncertain = true
                    a.baseline = a.rx
                    a.lastQualifyingAudioMs = nil
                    a.lastSnapshotMs = nil
                    a.verifiedPauseProofAt = nil
                    if a.phase == .receiving || a.phase == .paused {
                        a.phase = .verifying
                    }
                    active = a
                    ensureActiveRemovalInLedger()
                }
                if var s = staged {
                    s.selected = nil
                    s.pathUncertain = true
                    s.baseline = s.rx
                    s.lastQualifyingAudioMs = nil
                    s.lastSnapshotMs = nil
                    s.verifiedPauseProofAt = nil
                    if s.phase == .receiving || s.phase == .paused {
                        s.phase = .verifying
                    }
                    staged = s
                }
                if let a = active, a.peerCreated {
                    expectedRecheckIDs.insert(a.id)
                }
                if let s = staged, s.peerCreated {
                    expectedRecheckIDs.insert(s.id)
                }
                expectListenRefresh = true
                allowArm(.recheck, nil, dueMs: satAdd(nowMs, Timing.receiverRecheckIntervalMs))
            }

        case let .listenerFailed(tok):
            if !asleep && tok == listenerToken {
                if case .listening = listenerState {
                    expectListenRefresh = true
                    allowArm(.recheck, nil, dueMs: satAdd(nowMs, Timing.receiverRecheckIntervalMs))
                }
            }

        case let .listener(tok, newListener, invalidLinks):
            if !asleep && tok == listenerToken {
                listenerState = newListener
                if outstandingListen?.token == tok {
                    outstandingListen = nil
                }
                func isInvalid(_ slot: LinkLedger) -> Bool {
                    if invalidLinks.contains(slot.id) { return true }
                    if case let .listening(addr, idx, _) = newListener {
                        return slot.boundary.localAddress != addr || slot.boundary.localInterfaceIndex != idx
                    }
                    return false
                }
                let invStaged = staged.flatMap { isInvalid($0) ? $0.id : nil }
                let invActive = active.flatMap { isInvalid($0) ? $0.id : nil }
                if let sid = invStaged { removeLinkInLedger(id: sid) }
                if let aid = invActive { removeLinkInLedger(id: aid) }
            }

        case .pairing, .storeFailed:
            break

        case let .credential(active: newRev):
            let oldRev = credential
            credential = newRev
            if !asleep && newRev != oldRev {
                let invStaged = staged.flatMap { $0.revision != newRev ? $0.id : nil }
                let invActive = active.flatMap { $0.revision != newRev ? $0.id : nil }
                if let sid = invStaged { removeLinkInLedger(id: sid) }
                if let aid = invActive { removeLinkInLedger(id: aid) }
            }

        case let .offer(id, ticket, peer, rev, session, boundary, sdp):
            if !asleep,
               let activeRev = credential,
               activeRev == rev,
               isBoundaryAvailableInLedger(boundary),
               active?.session != session,
               active?.id != id
            {
                let admit: Bool
                if let existing = staged {
                    let canReplace = existing.peer == peer
                        && existing.revision == rev
                        && existing.session != session
                        && existing.id != id
                        && !existing.isLedgerVerified
                        && !existing.everVerified
                        && existing.rx == 0
                        && trackedRoute != existing.id
                    if canReplace && isValidSDP(sdp) {
                        removeLinkInLedger(id: existing.id)
                        admit = true
                    } else {
                        admit = false
                    }
                } else {
                    admit = isValidSDP(sdp)
                }

                if admit {
                    staged = LinkLedger(
                        id: id,
                        peer: peer,
                        revision: rev,
                        session: session,
                        boundary: boundary,
                        ticket: ticket,
                        phase: .answering
                    )
                    expectCreateForID = id
                    allowArm(.answer, id, dueMs: satAdd(nowMs, Timing.receiverAnswerTimeoutMs))
                }
            }

        case let .cancelled(id, ticket):
            if !asleep, let s = staged, s.id == id, s.phase == .answering, s.ticket == ticket {
                removeLinkInLedger(id: id)
            }

        case let .replied(id, ticket, result):
            if !asleep, var s = staged, s.id == id, s.committed, s.ticket == ticket {
                s.ticket = nil
                s.outstandingAnswerReply = false
                staged = s
                if case .failure = result {
                    removeLinkInLedger(id: id)
                }
            }

        case let .output(tok, newOut):
            if !asleep && tok == outputToken {
                if newOut == .running {
                    blackHolePresent = true
                }
                if newOut == .stopped && !hasCommittedLinksInLedger && blackHolePresent == false {
                    outputState = .deviceMissing
                } else {
                    outputState = newOut
                }
                switch newOut {
                case .starting:
                    outstandingOutputOpen = tok
                case .running:
                    outstandingOutputOpen = nil
                case .deviceMissing, .failed, .stopped:
                    outstandingOutputOpen = nil
                    if hasCommittedLinksInLedger && scheduledAlarm(kind: .outputRetry, link: nil) == nil {
                        allowArm(.outputRetry, nil, dueMs: satAdd(nowMs, Timing.receiverOutputRetryDelayMs))
                    }
                }
            }

        case .deviceReturned:
            if !asleep {
                blackHolePresent = true
                if hasCommittedLinksInLedger {
                    if outputState != .running && outstandingOutputOpen == nil {
                        expectOutputOpenAllowed = true
                    }
                } else if outputState == .deviceMissing {
                    outputState = .stopped
                }
            }

        case let .blackHolePresent(present):
            blackHolePresent = present
            if !asleep {
                if hasCommittedLinksInLedger {
                    if present && outputState != .running && outstandingOutputOpen == nil {
                        expectOutputOpenAllowed = true
                    }
                } else if !present {
                    if outputState != .running {
                        outputState = .deviceMissing
                    }
                } else if outputState == .deviceMissing {
                    outputState = .stopped
                }
            }

        case let .requestMute(desiredMuted):
            if !asleep,
               let a = active,
               a.committed,
               a.channelOpen,
               a.isLedgerVerified,
               let cred = credential,
               a.revision == cred,
               (a.phase == .receiving || a.phase == .paused),
               (desiredMuted || (a.phase == .receiving && a.capture == CaptureStateWireName.runningName && outputState == .running))
            {
                let muteUnknownNow: Bool = a.controlDelayed
                    || a.muteUnconfirmed
                    || a.lastSnapshotMs == nil
                    || (nowMs >= a.lastSnapshotMs! && (nowMs - a.lastSnapshotMs!) >= Timing.receiverSenderDeadlineMs)
                if let pending = pendingMuteRequest, pending.linkID == a.id {
                    if pending.desiredMuted != desiredMuted {
                        let nextReqID = (lastSentMuteRequestID[a.id] ?? 0) &+ 1
                        if nextReqID >= 1 {
                            lastSentMuteRequestID[a.id] = nextReqID
                            lastMuteError = nil
                            pendingMuteRequest = ReceiverPendingMuteRequest(
                                linkID: a.id,
                                requestID: nextReqID,
                                desiredMuted: desiredMuted,
                                baseMuteRevision: a.muteRevision,
                                requestedAtMs: nowMs
                            )
                            expectedMuteRequests.append((a.id, nextReqID, desiredMuted, a.muteRevision))
                            allowArm(.muteConfirm, a.id, dueMs: satAdd(nowMs, Timing.receiverMuteConfirmTimeoutMs))
                        }
                    }
                } else if !desiredMuted && !a.muted && !muteUnknownNow {
                    lastMuteError = nil
                } else {
                    let nextReqID = (lastSentMuteRequestID[a.id] ?? 0) &+ 1
                    if nextReqID >= 1 {
                        lastSentMuteRequestID[a.id] = nextReqID
                        lastMuteError = nil
                        pendingMuteRequest = ReceiverPendingMuteRequest(
                            linkID: a.id,
                            requestID: nextReqID,
                            desiredMuted: desiredMuted,
                            baseMuteRevision: a.muteRevision,
                            requestedAtMs: nowMs
                        )
                        expectedMuteRequests.append((a.id, nextReqID, desiredMuted, a.muteRevision))
                        allowArm(.muteConfirm, a.id, dueMs: satAdd(nowMs, Timing.receiverMuteConfirmTimeoutMs))
                    }
                }
            }

        case let .link(evEpoch, id, linkEvent):
            if evEpoch == prevEpoch && !asleep && (active?.id == id || staged?.id == id) {
                switch linkEvent {
                case let .created(result):
                    if var s = staged, s.id == id, s.phase == .answering, s.outstandingCreate, !s.outstandingAnswer {
                        s.outstandingCreate = false
                        switch result {
                        case .success:
                            s.peerCreated = true
                            staged = s
                            expectAnswerForID = id
                        case .failure:
                            staged = s
                            removeLinkInLedger(id: id)
                        }
                    }

                case let .answerReady(ticket, rev, result):
                    if var s = staged, s.id == id, s.phase == .answering, s.outstandingAnswer, s.ticket == ticket {
                        s.outstandingAnswer = false
                        switch result {
                        case .failure:
                            staged = s
                            removeLinkInLedger(id: id)
                        case let .success(answerSDP):
                            if let rev,
                               let cred = credential,
                               rev == cred,
                               rev == s.revision,
                               isBoundaryAvailableInLedger(s.boundary),
                               active?.session != s.session,
                               isValidSDP(answerSDP)
                            {
                                let wasIdle = !hasCommittedLinksInLedger
                                s.committed = true
                                s.phase = .verifying
                                s.outstandingAnswerReply = true
                                staged = s
                                if wasIdle && outputState != .running && outstandingOutputOpen == nil {
                                    expectOutputOpenAllowed = true
                                }
                                allowArm(.verify, id, dueMs: satAdd(nowMs, Timing.receiverVerifyTimeoutMs))
                                if s.hasBoundaryMismatch {
                                    removeLinkInLedger(id: id)
                                } else if s.isLedgerVerified {
                                    staged?.everVerified = true
                                    if s.channelOpen && !s.monitoring {
                                        startMonitoringInLedger(id: id, isActive: false)
                                    }
                                }
                            } else {
                                staged = s
                                removeLinkInLedger(id: id)
                            }
                        }
                    }

                case let .transport(ice, dtls, selected):
                    let isAct = (active?.id == id)
                    if var slot = isAct ? active : staged, slot.id == id {
                        let wasVer = slot.isLedgerVerified
                        slot.ice = ice
                        slot.dtls = dtls
                        slot.selected = selected
                        if ice && dtls && selected == slot.boundary {
                            slot.pathUncertain = false
                        }
                        if isAct { active = slot } else { staged = slot }

                        if slot.hasBoundaryMismatch {
                            removeLinkInLedger(id: id)
                        } else {
                            let nowVer = slot.isLedgerVerified
                            if nowVer {
                                slot.everVerified = true
                            }
                            if wasVer && !nowVer {
                                slot.baseline = slot.rx
                                slot.lastQualifyingAudioMs = nil
                                slot.lastSnapshotMs = nil
                                slot.verifiedPauseProofAt = nil
                                if slot.phase == .receiving || slot.phase == .paused {
                                    slot.phase = .verifying
                                }
                                if isAct {
                                    active = slot
                                    ensureActiveRemovalInLedger()
                                } else {
                                    staged = slot
                                }
                            } else if !nowVer {
                                slot.verifiedPauseProofAt = nil
                                if isAct { active = slot } else { staged = slot }
                            } else if !wasVer && nowVer {
                                if isAct { active = slot } else { staged = slot }
                                if slot.channelOpen && !slot.monitoring {
                                    startMonitoringInLedger(id: id, isActive: isAct)
                                } else if slot.monitoring {
                                    slot.baseline = slot.rx
                                    if isAct { active = slot } else { staged = slot }
                                    if LedgerCaptureTable.isWireRunning(slot.capture) && slot.phase != .stalled {
                                        if scheduledAlarm(kind: .audio, link: id) == nil {
                                            allowArm(.audio, id, dueMs: satAdd(nowMs, Timing.receiverAudioDeadlineMs))
                                        }
                                    }
                                }
                            }
                        }
                    }

                case .channelOpen:
                    let isAct = (active?.id == id)
                    if var slot = isAct ? active : staged, slot.id == id {
                        slot.channelOpen = true
                        if isAct { active = slot } else { staged = slot }
                        if slot.isLedgerVerified && !slot.monitoring {
                            startMonitoringInLedger(id: id, isActive: isAct)
                        }
                    }

                case let .control(control):
                    let isAct = (active?.id == id)
                    if var slot = isAct ? active : staged, slot.id == id, slot.committed, slot.channelOpen {
                        switch control {
                        case let .state(seq, ack, capture, muted, muteRev):
                            if seq == 0 {
                                removeLinkInLedger(id: id)
                            } else if seq <= slot.seenSeq {
                                break
                            } else if ack > slot.sentSeq {
                                removeLinkInLedger(id: id)
                            } else if let captureClass = LedgerCaptureTable.classifyWire(capture) {
                                switch captureClass {
                                case .terminal:
                                    removeLinkInLedger(id: id)

                                case .knownPause:
                                    let prevMuted = slot.muted
                                    let prevMuteRev = slot.muteRevision
                                    slot.seenSeq = seq
                                    slot.ack = ack
                                    slot.muted = muted
                                    slot.muteRevision = muteRev
                                    slot.capture = capture
                                    if isAct {
                                        if let pending = pendingMuteRequest, pending.linkID == id {
                                            let confirmed = (muted == pending.desiredMuted) && (muteRev > pending.baseMuteRevision)
                                            let unmuteRefused = (!pending.desiredMuted && muted && muteRev > pending.baseMuteRevision)
                                            if confirmed || unmuteRefused {
                                                pendingMuteRequest = nil
                                                lastMuteError = nil
                                            }
                                        } else if prevMuted != muted || prevMuteRev != muteRev {
                                            lastMuteError = nil
                                        }
                                    }

                                    if slot.isLedgerVerified && slot.monitoring {
                                        slot.controlDelayed = false
                                        slot.muteUnconfirmed = false
                                        slot.lastSnapshotMs = nowMs
                                        slot.verifiedPauseProofAt = nowMs
                                        allowArm(.sender, id, dueMs: satAdd(nowMs, Timing.receiverSenderDeadlineMs))
                                    } else {
                                        slot.lastSnapshotMs = nil
                                        slot.verifiedPauseProofAt = nil
                                    }

                                    audioCancelledThisStep.insert(id)
                                    slot.baseline = slot.rx
                                    slot.lastQualifyingAudioMs = nil
                                    if isAct { active = slot } else { staged = slot }
                                    evaluatePausedSelectionInLedger(id: id, isActive: isAct)
                                    if isAct {
                                        ensureActiveRemovalInLedger()
                                    }

                                case .running:
                                    let prevCapture = slot.capture
                                    let prevPhase = slot.phase
                                    let prevMuted = slot.muted
                                    let prevMuteRev = slot.muteRevision
                                    slot.seenSeq = seq
                                    slot.ack = ack
                                    slot.muted = muted
                                    slot.muteRevision = muteRev
                                    slot.capture = capture
                                    if isAct {
                                        if let pending = pendingMuteRequest, pending.linkID == id {
                                            let confirmed = (muted == pending.desiredMuted) && (muteRev > pending.baseMuteRevision)
                                            let unmuteRefused = (!pending.desiredMuted && muted && muteRev > pending.baseMuteRevision)
                                            if confirmed || unmuteRefused {
                                                pendingMuteRequest = nil
                                                lastMuteError = nil
                                            }
                                        } else if prevMuted != muted || prevMuteRev != muteRev {
                                            lastMuteError = nil
                                        }
                                    }

                                    if slot.isLedgerVerified && slot.monitoring {
                                        slot.controlDelayed = false
                                        slot.muteUnconfirmed = false
                                        slot.lastSnapshotMs = nowMs
                                        slot.verifiedPauseProofAt = nil
                                        allowArm(.sender, id, dueMs: satAdd(nowMs, Timing.receiverSenderDeadlineMs))
                                    } else {
                                        slot.lastSnapshotMs = nil
                                        slot.verifiedPauseProofAt = nil
                                    }

                                    if !LedgerCaptureTable.isWireRunning(prevCapture) {
                                        slot.baseline = slot.rx
                                        slot.lastQualifyingAudioMs = nil
                                        if prevPhase != .stalled {
                                            slot.phase = .verifying
                                        }
                                        if isAct { active = slot } else { staged = slot }
                                        if slot.monitoring {
                                            allowArm(.audio, id, dueMs: satAdd(nowMs, Timing.receiverAudioDeadlineMs))
                                        }
                                    } else if prevPhase == .stalled {
                                        slot.baseline = slot.rx
                                        if isAct { active = slot } else { staged = slot }
                                    } else {
                                        if isAct { active = slot } else { staged = slot }
                                    }
                                }
                            } else {
                                removeLinkInLedger(id: id)
                            }

                        case let .bye(seq, _):
                            if seq == 0 {
                                removeLinkInLedger(id: id)
                            } else if seq > slot.seenSeq {
                                slot.seenSeq = seq
                                if isAct { active = slot } else { staged = slot }
                                removeLinkInLedger(id: id)
                            }

                        case let .ping(seq, _):
                            if seq == 0 {
                                removeLinkInLedger(id: id)
                            } else if seq > slot.seenSeq {
                                slot.seenSeq = seq
                                if isAct { active = slot } else { staged = slot }
                            }

                        case .health, .pong, .muteRequest:
                            removeLinkInLedger(id: id)
                        }
                    }

                case let .packets(rxCount):
                    let isAct = (active?.id == id)
                    if var slot = isAct ? active : staged, slot.id == id, slot.committed, rxCount >= slot.rx {
                        let prevBaseline = slot.baseline
                        slot.rx = rxCount
                        if slot.isLedgerVerified,
                           slot.monitoring,
                           LedgerCaptureTable.isWireRunning(slot.capture),
                           let cred = credential,
                           slot.revision == cred
                        {
                            if rxCount > prevBaseline {
                                slot.baseline = rxCount
                                slot.lastQualifyingAudioMs = nowMs
                                allowArm(.audio, id, dueMs: satAdd(nowMs, Timing.receiverAudioDeadlineMs))
                                if !isAct {
                                    // B wins!
                                    activeEnteredReceivingThisStep = true
                                    if let oldA = active {
                                        lastSentMuteRequestID.removeValue(forKey: oldA.id)
                                        if pendingMuteRequest?.linkID == oldA.id {
                                            pendingMuteRequest = nil
                                        }
                                    }
                                    lastMuteError = nil
                                    slot.phase = .receiving
                                    slot.stallCause = nil
                                    active = slot
                                    staged = nil
                                } else {
                                    if slot.phase != .receiving {
                                        activeEnteredReceivingThisStep = true
                                    }
                                    slot.phase = .receiving
                                    slot.stallCause = nil
                                    active = slot
                                    if let s = staged, slot.isLiveReturnPath(nowMs: nowMs) {
                                        removeLinkInLedger(id: s.id)
                                    }
                                }
                            } else {
                                if isAct { active = slot } else { staged = slot }
                            }
                        } else {
                            slot.baseline = rxCount
                            if isAct { active = slot } else { staged = slot }
                        }
                    }

                case .closed:
                    removeLinkInLedger(id: id)

                case .opened, .prepared, .negotiated, .applied:
                    break
                }
            }

        case let .fired(evEpoch, alarm):
            if evEpoch == prevEpoch && !asleep, removeScheduled(epoch: evEpoch, alarm: alarm) {
                if isTimerGuardSatisfiedInLedger(alarm) {
                    if nowMs < alarm.dueMs {
                        allowArm(alarm.kind, alarm.link, dueMs: alarm.dueMs)
                    } else {
                        switch alarm.kind {
                        case .recheck:
                            expectListenRefresh = true
                            allowArm(.recheck, nil, dueMs: satAdd(nowMs, Timing.receiverRecheckIntervalMs))

                        case .answer, .verify:
                            if let id = alarm.link, staged?.id == id {
                                removeLinkInLedger(id: id)
                            }

                        case .health:
                            if let id = alarm.link, linkLedger(for: id) != nil {
                                allowArm(.health, id, dueMs: satAdd(nowMs, Timing.receiverHealthIntervalMs))
                            }

                        case .sender:
                            if let id = alarm.link {
                                if var s = staged, s.id == id {
                                    if s.isLedgerVerified && LedgerCaptureTable.isWireRunning(s.capture) {
                                        s.controlDelayed = true
                                        staged = s
                                    } else {
                                        removeLinkInLedger(id: id)
                                    }
                                } else if var a = active, a.id == id {
                                    if a.isLedgerVerified && LedgerCaptureTable.isWireRunning(a.capture) {
                                        a.controlDelayed = true
                                        active = a
                                    } else {
                                        a.phase = .stalled
                                        if a.stallCause == nil { a.stallCause = .missingControl }
                                        a.lastSnapshotMs = nil
                                        a.verifiedPauseProofAt = nil
                                        a.lastQualifyingAudioMs = nil
                                        a.controlDelayed = true
                                        active = a
                                        if pendingMuteRequest?.linkID == id {
                                            pendingMuteRequest = nil
                                        }
                                        if scheduledAlarm(kind: .drop, link: id) == nil {
                                            allowArm(.drop, id, dueMs: satAdd(nowMs, Timing.receiverDropTimeoutMs))
                                        }
                                    }
                                }
                            }

                        case .audio:
                            if let id = alarm.link {
                                if staged?.id == id {
                                    removeLinkInLedger(id: id)
                                } else if var a = active, a.id == id {
                                    a.phase = .stalled
                                    if a.stallCause == nil { a.stallCause = .missingAudio }
                                    a.baseline = a.rx
                                    a.lastQualifyingAudioMs = nil
                                    active = a
                                    if pendingMuteRequest?.linkID == id {
                                        pendingMuteRequest = nil
                                    }
                                    if scheduledAlarm(kind: .drop, link: id) == nil {
                                        allowArm(.drop, id, dueMs: satAdd(nowMs, Timing.receiverDropTimeoutMs))
                                    }
                                }
                            }

                        case .drop:
                            if let id = alarm.link, active?.id == id {
                                removeLinkInLedger(id: id)
                            }

                        case .muteConfirm:
                            if let id = alarm.link, var a = active, a.id == id, let pending = pendingMuteRequest, pending.linkID == id {
                                pendingMuteRequest = nil
                                a.muteUnconfirmed = true
                                active = a
                                lastMuteError = .timedOut(desiredMuted: pending.desiredMuted)
                            }

                        case .outputRetry:
                            if hasCommittedLinksInLedger && outputState != .running && outstandingOutputOpen == nil {
                                expectOutputOpenAllowed = true
                            }

                        case .outputStop:
                            if !hasCommittedLinksInLedger {
                                expectOutputStopAllowed = true
                            }

                        case .retry, .open, .negotiation, .snapshot, .report:
                            break
                        }
                    }
                }
            }

        case .start, .stop, .mute, .publishStateSnapshot, .settings, .foreground, .permission, .capture, .startFailed:
            break
        }

        // ---- 2. Validate EVERY emitted effect in exact order ----
        var sawListenRefresh = false
        var sawSleepListenStop = false
        var sawCancelPairing = false
        var sawOutputStop = false
        var sawCreateForID: UUID? = nil
        var sawAnswerForID: UUID? = nil
        var closedInEffectsThisStep: Set<UUID> = []

        for (idx, effect) in effects.enumerated() {
            if enteringShutdown {
                switch effect {
                case .cancelPairing:
                    if let err = consumeShutdownRelease(.cancelPairing, idx: idx) { return err }
                case .listen(_, port: nil):
                    if let err = consumeShutdownRelease(.stopListener, idx: idx) { return err }
                case .output(_, run: false):
                    if let err = consumeShutdownRelease(.stopOutput, idx: idx) { return err }
                case let .route(from: .some(fromID), to: nil):
                    if let err = consumeShutdownRelease(.detachRoute(linkID: fromID), idx: idx) { return err }
                case let .cancel(ep, alarm):
                    if let err = consumeShutdownRelease(.cancelAlarm(epoch: ep, alarm: alarm), idx: idx) { return err }
                case let .reply(id, ticket, .close):
                    if let err = consumeShutdownRelease(.ticketCloseRefusal(linkID: id, ticket: ticket), idx: idx) { return err }
                case let .link(ep, id, .send(.bye(_, reason))):
                    if let err = consumeShutdownRelease(.linkBye(epoch: ep, linkID: id, reason: reason), idx: idx) { return err }
                case let .link(ep, id, .close):
                    if let err = consumeShutdownRelease(.linkClose(epoch: ep, linkID: id), idx: idx) { return err }
                default:
                    return "Shutdown multiset violated: Receiver effect[\(idx)] emitted non-release effect \(effect)"
                }
            }

            switch effect {
            case let .listen(tok, port):
                guard tok > listenerToken else {
                    return "Receiver effect[\(idx)]: .listen token \(tok) did not advance past \(listenerToken)"
                }
                listenerToken = tok
                if let port {
                    guard expectListenRefresh else {
                        return "Receiver effect[\(idx)]: unexpected .listen(token: \(tok), port: \(port))"
                    }
                    sawListenRefresh = true
                    outstandingListen = (tok, port)
                } else {
                    guard expectSleepListenStop else {
                        return "Receiver effect[\(idx)]: unexpected .listen(port: nil) outside sleep"
                    }
                    sawSleepListenStop = true
                    outstandingListen = nil
                    listenerState = .stopped
                }

            case let .output(tok, run):
                guard tok > outputToken else {
                    return "Receiver effect[\(idx)]: .output token \(tok) did not advance past \(outputToken)"
                }
                outputToken = tok
                if run {
                    guard expectOutputOpenAllowed, outstandingOutputOpen == nil else {
                        return "Receiver effect[\(idx)]: unauthorized or overlapping .output(run: true)"
                    }
                    expectOutputOpenAllowed = false
                    outstandingOutputOpen = tok
                    outputState = .starting
                } else {
                    guard expectOutputStopAllowed else {
                        return "Receiver effect[\(idx)]: unauthorized .output(run: false)"
                    }
                    sawOutputStop = true
                    outstandingOutputOpen = nil
                    outputState = (!asleep && !enteringShutdown && blackHolePresent == false) ? .deviceMissing : .stopped
                }

            case let .route(from, to):
                if from != trackedRoute {
                    return "Invariant (c): Receiver effect[\(idx)] .route(from: \(String(describing: from)), to: \(String(describing: to))) disagrees with trackedRoute \(String(describing: trackedRoute))"
                }
                trackedRoute = to
                if let to {
                    guard !asleep,
                          let a = active,
                          a.id == to,
                          a.phase == .receiving,
                          a.isLedgerVerified,
                          let cred = credential,
                          a.revision == cred,
                          LedgerCaptureTable.isWireRunning(a.capture),
                          let lastAud = a.lastQualifyingAudioMs,
                          lastAud == nowMs
                    else {
                        return "Invariant (c): Receiver effect[\(idx)] routed link \(to) without fresh verified running audio progress and active credential"
                    }
                    // Audio watchdog must already be scheduled for this routed link!
                    guard let audAlarm = scheduledAlarm(kind: .audio, link: to),
                          audAlarm.alarm.dueMs <= satAdd(lastAud, Timing.receiverAudioDeadlineMs)
                    else {
                        return "Invariant (a/c): Receiver effect[\(idx)] routed link \(to) without valid armed .audio watchdog"
                    }
                }

            case let .arm(ep, alarm):
                if ep != prevEpoch {
                    return "Invariant (a): Receiver effect[\(idx)] .arm(\(alarm.kind)) used wrong epoch \(ep) != \(prevEpoch)"
                }
                switch alarm.kind {
                case .answer, .verify, .health, .sender, .audio, .drop, .muteConfirm, .outputRetry, .outputStop, .recheck:
                    break
                case .retry, .open, .negotiation, .snapshot, .report:
                    return "Invariant (a): Receiver effect[\(idx)] armed Sender-only alarm \(alarm.kind)"
                }
                if let existing = scheduledAlarm(kind: alarm.kind, link: alarm.link) {
                    return "Invariant (a): Receiver effect[\(idx)] armed duplicate (\(alarm.kind), \(String(describing: alarm.link))) without cancelling \(existing.alarm)"
                }
                let scope = AlarmScope(kind: alarm.kind, link: alarm.link)
                guard let permitted = allowedArms[scope], permitted.contains(alarm.dueMs) else {
                    return "Invariant (a): Receiver effect[\(idx)] armed \(alarm.kind)(link: \(String(describing: alarm.link)), dueMs: \(alarm.dueMs)) without qualifying progress (allowed: \(String(describing: allowedArms[scope])))"
                }
                scheduledAlarms.append(ScheduledAlarmEntry(epoch: ep, alarm: alarm))

            case let .cancel(ep, alarm):
                guard ep == prevEpoch else {
                    return "Invariant (a): Receiver effect[\(idx)] .cancel(\(alarm.kind)) used wrong epoch \(ep) != \(prevEpoch)"
                }
                guard removeScheduled(epoch: ep, alarm: alarm) else {
                    return "Invariant (a): Receiver effect[\(idx)] cancelled alarm \(alarm) that was not scheduled in ledger"
                }

            case let .link(ep, id, linkEffect):
                guard ep == prevEpoch else {
                    return "Receiver effect[\(idx)]: .link(\(linkEffect)) used wrong epoch \(ep) != \(prevEpoch)"
                }
                switch linkEffect {
                case .create:
                    guard expectCreateForID == id, var s = staged, s.id == id else {
                        return "Receiver effect[\(idx)]: unexpected .create on \(id)"
                    }
                    sawCreateForID = id
                    s.outstandingCreate = true
                    staged = s

                case .answer:
                    guard expectAnswerForID == id, var s = staged, s.id == id else {
                        return "Receiver effect[\(idx)]: unexpected .answer on \(id)"
                    }
                    sawAnswerForID = id
                    s.outstandingAnswer = true
                    staged = s

                case let .send(control):
                    switch control {
                    case let .health(seq, _, rx, selected, output):
                        // Validate EVERY health effect IN ORDER against our independent ledger AT THIS EXACT EFFECT INDEX!
                        let expectedSelected = isLinkSelectedInLedger(id)
                        if selected != expectedSelected {
                            return "Invariant (d): Receiver effect[\(idx)] sent health(selected: \(selected)) on \(id) but independent ledger choice at this point is \(expectedSelected) (trackedRoute=\(String(describing: trackedRoute)))"
                        }
                        let expectedOutput = (outputState == .running)
                        if output != expectedOutput {
                            return "Invariant (d): Receiver effect[\(idx)] sent health(output: \(output)) on \(id) but ledger outputState is \(outputState)"
                        }
                        let isAct = (active?.id == id)
                        if var slot = isAct ? active : staged, slot.id == id {
                            if rx != slot.rx {
                                return "Invariant (d): Receiver effect[\(idx)] sent health(rx: \(rx)) != ledger rx \(slot.rx)"
                            }
                            if seq != slot.sentSeq &+ 1 {
                                return "Receiver effect[\(idx)]: health seq \(seq) != expected \(slot.sentSeq &+ 1)"
                            }
                            slot.sentSeq = seq
                            slot.sentHealthAt[seq] = nowMs
                            slot.pruneSentHealth(nowMs: nowMs)
                            if isAct { active = slot } else { staged = slot }
                        }
                        lastPublishedSelected[id] = selected
                        if selected,
                           let pending = pendingMuteRequest,
                           pending.desiredMuted,
                           pending.linkID == id,
                           let a = active,
                           a.id == id,
                           a.channelOpen
                        {
                            expectedMuteRequests.append((id, pending.requestID, true, pending.baseMuteRevision))
                        }

                    case let .muteRequest(seq, reqID, wantedMuted, wantedMuteRev):
                        guard !expectedMuteRequests.isEmpty else {
                            return "Remote mute invariant violated: Receiver effect[\(idx)] emitted unexpected .muteRequest(\(control)) on \(id)"
                        }
                        let exp = expectedMuteRequests.removeFirst()
                        guard exp.linkID == id,
                              exp.requestID == reqID,
                              exp.desiredMuted == wantedMuted,
                              exp.muteRev == wantedMuteRev
                        else {
                            return "Remote mute invariant violated: Receiver effect[\(idx)] emitted unexpected .muteRequest(\(control)) on \(id) (expected \(exp))"
                        }
                        if var slot = active, slot.id == id {
                            if seq != slot.sentSeq &+ 1 {
                                return "Receiver effect[\(idx)]: muteRequest seq \(seq) != expected \(slot.sentSeq &+ 1)"
                            }
                            slot.sentSeq = seq
                            active = slot
                        }

                    case .pong:
                        let isAct = (active?.id == id)
                        if var slot = isAct ? active : staged, slot.id == id {
                            slot.sentSeq &+= 1
                            if isAct { active = slot } else { staged = slot }
                        }

                    case .bye:
                        break

                    case .state, .ping:
                        return "Receiver effect[\(idx)]: Sender-only control \(control) emitted by Receiver"
                    }

                case .recheckBoundary:
                    guard expectedRecheckIDs.remove(id) != nil else {
                        return "Receiver effect[\(idx)]: unexpected or duplicate .recheckBoundary on \(id)"
                    }
                    if trackedRoute == id {
                        return "Receiver effect[\(idx)]: .recheckBoundary emitted on \(id) before detaching route"
                    }

                case .close:
                    guard closedInEffectsThisStep.insert(id).inserted else {
                        return "Receiver effect[\(idx)]: duplicate .close on link \(id)"
                    }
                    if trackedRoute == id {
                        return "Invariant (c): Receiver effect[\(idx)] emitted .close on routed link \(id) before detaching route"
                    }
                    if scheduledAlarms.contains(where: { $0.alarm.link == id }) {
                        return "Invariant (a): Receiver effect[\(idx)] emitted .close on \(id) while scoped alarms remained armed"
                    }
                    lastPublishedSelected.removeValue(forKey: id)

                case .open, .prepare, .negotiate, .applyAnswer, .gate:
                    return "Receiver effect[\(idx)]: Sender-only link effect \(linkEffect) emitted by Receiver"
                }

            case .cancelPairing:
                sawCancelPairing = true

            case let .reply(id, ticket, _):
                guard repliedTickets.insert(ticket).inserted else {
                    return "Receiver effect[\(idx)]: duplicate .reply for ticket \(ticket) on link \(id)"
                }

            case .notify:
                break

            case .requestPermission, .checkPermissionStatus, .start, .stop, .retryCapture, .mute, .remoteMuteRequest, .applySettings:
                return "Receiver effect[\(idx)]: Sender-only effect \(effect) emitted by Receiver"
            }
        }

        // Complete sleep or shutdown epoch advance in ledger.
        if enteringShutdown {
            if !expectedShutdownReleases.isEmpty {
                return "Shutdown multiset violated: Receiver omitted expected release(s) \(expectedShutdownReleases)"
            }
            if !sawCancelPairing {
                return "Shutdown invariant violated: Receiver .shutdown did not emit .cancelPairing"
            }
            if !sawSleepListenStop {
                return "Shutdown invariant violated: Receiver .shutdown did not emit .listen(port: nil)"
            }
            if !sawOutputStop {
                return "Shutdown invariant violated: Receiver .shutdown did not emit .output(run: false)"
            }
            isShutdown = true
            epoch &+= 1
            lastPublishedSelected.removeAll()
        } else if !wasAsleep && asleep {
            if !sawSleepListenStop {
                return "Invariant (a): Receiver .sleep did not emit .listen(port: nil)"
            }
            epoch &+= 1
            lastPublishedSelected.removeAll()
        }
        _ = expectCancelPairing

        // ---- 3. Verify required effects were NOT dropped (catches missing .listen/.create/.answer!) ----
        if expectListenRefresh && !sawListenRefresh {
            return "Invariant (a): Receiver failed to emit .listen on listener refresh event \(event)"
        }
        if let expCreate = expectCreateForID, sawCreateForID != expCreate {
            return "Invariant (a): Receiver admitted offer \(expCreate) without emitting .create"
        }
        if let expAnswer = expectAnswerForID, sawAnswerForID != expAnswer {
            return "Invariant (a): Receiver completed .created on \(expAnswer) without emitting .answer"
        }
        if !expectedRecheckIDs.isEmpty {
            return "Receiver failed to emit .recheckBoundary for surviving link(s) \(expectedRecheckIDs) on .pathChanged"
        }
        if !expectedMuteRequests.isEmpty {
            return "Remote mute invariant violated: Receiver failed to emit expected .muteRequest(s) \(expectedMuteRequests)"
        }

        // ---- 4. Compare independent ledger against observable machine state ----
        let afterState = after.state
        let afterRouted = after.routedLinkID
        if afterState.epoch != epoch {
            return "Receiver epoch mismatch: ledger=\(epoch), machine=\(afterState.epoch)"
        }
        if afterState.asleep != asleep {
            return "Receiver asleep mismatch: ledger=\(asleep), machine=\(afterState.asleep)"
        }
        if afterState.listenerToken != listenerToken {
            return "Receiver listenerToken mismatch: ledger=\(listenerToken), machine=\(afterState.listenerToken)"
        }
        if afterState.outputToken != outputToken {
            return "Receiver outputToken mismatch: ledger=\(outputToken), machine=\(afterState.outputToken)"
        }
        if afterState.blackHolePresent != blackHolePresent {
            return "Receiver blackHolePresent mismatch: ledger=\(String(describing: blackHolePresent)), machine=\(String(describing: afterState.blackHolePresent))"
        }
        if afterState.output != outputState {
            return "Receiver output mismatch: ledger=\(outputState), machine=\(afterState.output)"
        }
        if afterState.isShutdown != isShutdown {
            return "Receiver isShutdown mismatch: ledger=\(isShutdown), machine=\(afterState.isShutdown)"
        }
        if trackedRoute != afterRouted {
            return "Invariant (c): Receiver trackedRoute (\(String(describing: trackedRoute))) != machine.routedLinkID (\(String(describing: afterRouted)))"
        }

        // Exact alarm ledger equality (catches state-only alarms without emitted .arm!).
        let ledgerAlarmSet = Set(scheduledAlarms.map(\.alarm))
        if ledgerAlarmSet != afterState.alarms {
            return "Invariant (a): Receiver scheduled alarm ledger (\(ledgerAlarmSet)) != machine state.alarms (\(afterState.alarms))"
        }
        if scheduledAlarms.count != ledgerAlarmSet.count {
            return "Invariant (a): Duplicate alarms in Receiver scheduled ledger"
        }

        // Shutdown hygiene.
        if isShutdown {
            if afterState.active != nil || afterState.staged != nil {
                return "Shutdown invariant violated: Receiver shut down with live link(s)"
            }
            if !scheduledAlarms.isEmpty {
                return "Shutdown invariant violated: Receiver shut down with leaked scheduled alarms"
            }
            if trackedRoute != nil || afterRouted != nil {
                return "Shutdown invariant violated: Receiver shut down while routing audio"
            }
            if afterState.output != .stopped || afterState.listener != .stopped || afterState.pairing {
                return "Shutdown invariant violated: Receiver shut down without stopping output, listener, and pairing"
            }
            shutdownSnapshot = afterState
            return nil
        }

        // Asleep hygiene.
        if asleep {
            if afterState.active != nil || afterState.staged != nil {
                return "Invariant (a): Receiver asleep with live link(s)"
            }
            if !scheduledAlarms.isEmpty {
                return "Invariant (a): Receiver asleep with leaked scheduled alarms"
            }
            if trackedRoute != nil || afterRouted != nil {
                return "Invariant (c): Receiver asleep while routing audio"
            }
            if afterState.output != .stopped || afterState.listener != .stopped {
                return "Invariant (a): Receiver asleep without stopping output and listener"
            }
            return nil
        }

        // Active / staged identity check against ledger.
        if afterState.active?.id != active?.id {
            return "Invariant (c/d): Receiver active link mismatch: ledger=\(String(describing: active?.id)), machine=\(String(describing: afterState.active?.id))"
        }
        if afterState.staged?.id != staged?.id {
            return "Invariant (c/d): Receiver staged link mismatch: ledger=\(String(describing: staged?.id)), machine=\(String(describing: afterState.staged?.id))"
        }
        if let a = active?.id, let s = staged?.id, a == s {
            return "Invariant (a): Receiver active and staged share identical ID \(a)"
        }

        // Alarm scope hygiene against ledger.
        for entry in scheduledAlarms {
            switch entry.alarm.kind {
            case .recheck, .outputRetry, .outputStop:
                if entry.alarm.link != nil {
                    return "Invariant (a): Receiver service alarm \(entry.alarm.kind) has non-nil link"
                }
            case .answer, .verify:
                guard let link = entry.alarm.link, link == staged?.id else {
                    return "Invariant (a): Receiver \(entry.alarm.kind) alarm not scoped to staged link"
                }
            case .drop, .muteConfirm:
                guard let link = entry.alarm.link, link == active?.id else {
                    return "Invariant (a): Receiver .\(entry.alarm.kind) alarm not scoped to active link"
                }
            case .health, .sender, .audio:
                guard let link = entry.alarm.link, (link == active?.id || link == staged?.id) else {
                    return "Invariant (a): Receiver orphan alarm \(entry.alarm)"
                }
            case .retry, .open, .negotiation, .snapshot, .report:
                return "Invariant (a): Sender-only alarm \(entry.alarm.kind) on Receiver"
            }
        }

        // Invariant (a), (c), (d) on staged B.
        if let s = staged, let afterStaged = afterState.staged {
            if credential == nil || s.revision != credential {
                return "Invariant (c): Receiver staged B revision != active credential"
            }
            if afterStaged.chosen {
                return "Invariant (d): Receiver staged B has chosen == true"
            }
            if trackedRoute == s.id {
                return "Invariant (c): Receiver routed staged B"
            }
            if afterStaged.phase != s.phase {
                return "Invariant (c/d): Receiver staged B phase (\(afterStaged.phase)) != ledger (\(s.phase))"
            }
            switch s.phase {
            case .answering:
                if s.committed || afterStaged.committed {
                    return "Invariant (a): Receiver staged B in .answering marked committed"
                }
                if scheduledAlarm(kind: .answer, link: s.id) == nil {
                    return "Invariant (a): Receiver staged B in .answering lacks scheduled .answer alarm"
                }
                if !s.outstandingCreate && !s.outstandingAnswer {
                    return "Invariant (a): Receiver staged B in .answering lacks outstanding .create or .answer effect"
                }
            case .verifying, .paused:
                if !s.committed {
                    return "Invariant (a): Receiver staged B in \(s.phase) not committed"
                }
                if scheduledAlarm(kind: .verify, link: s.id) == nil {
                    return "Invariant (a): Receiver staged B in \(s.phase) lacks scheduled .verify alarm"
                }
            default:
                return "Invariant (a): Receiver staged B in invalid phase \(s.phase)"
            }
            if s.channelOpen && s.committed && s.monitoring {
                if lastPublishedSelected[s.id] != false {
                    return "Invariant (d): Monitoring staged B lastPublishedSelected != false"
                }
            }
        }

        // Invariant (a), (c), (d) on active A (strictly from independent ledger!).
        if let a = active, let afterActive = afterState.active {
            if !a.committed || !a.monitoring {
                return "Invariant (a): Receiver active A must be committed and monitoring"
            }
            if credential == nil || a.revision != credential {
                return "Invariant (c): Receiver active A revision != active credential"
            }
            if afterActive.phase != a.phase {
                return "Invariant (c/d): Receiver active A phase (\(afterActive.phase)) != ledger (\(a.phase))"
            }
            switch a.phase {
            case .stalled:
                if scheduledAlarm(kind: .drop, link: a.id) == nil {
                    return "Invariant (a): Stalled Receiver active A lacks scheduled .drop alarm"
                }
                if afterActive.chosen {
                    return "Invariant (d): Stalled Receiver active A has chosen == true"
                }
                if after.activeStallCause != a.stallCause || after.activeStallCause == nil {
                    return "Invariant (a): Stalled Receiver active A stallCause (\(String(describing: after.activeStallCause))) != ledger (\(String(describing: a.stallCause)))"
                }
                if trackedRoute != nil {
                    return "Invariant (c): Receiver routes audio while active A is .stalled"
                }

            case .receiving:
                if after.activeStallCause != nil {
                    return "Invariant (a): Receiving active A still has non-nil activeStallCause"
                }
                if trackedRoute != a.id {
                    return "Invariant (c): Receiving active A is not routed"
                }
                if !a.isLedgerVerified {
                    return "Invariant (c): Receiving active A is not verified in ledger"
                }
                if !LedgerCaptureTable.isWireRunning(a.capture) {
                    return "Invariant (c): Receiving active A capture is not running"
                }
                guard let lastAud = a.lastQualifyingAudioMs else {
                    return "Invariant (c): Receiving active A has no fresh post-verification audio advance in ledger"
                }
                if activeEnteredReceivingThisStep && lastAud != nowMs {
                    return "Invariant (c): Active A entered .receiving using stale audio progress"
                }
                guard let audioEntry = scheduledAlarm(kind: .audio, link: a.id) else {
                    return "Invariant (a/c): Receiving active A lacks scheduled .audio watchdog"
                }
                if audioEntry.alarm.dueMs > satAdd(lastAud, Timing.receiverAudioDeadlineMs) {
                    return "Invariant (a/c): Receiving active A .audio dueMs (\(audioEntry.alarm.dueMs)) exceeds last audio advance (\(lastAud)) + \(Timing.receiverAudioDeadlineMs) ms"
                }

            case .paused:
                if trackedRoute != nil {
                    return "Invariant (c): Receiver routes audio while active A is .paused"
                }
                guard LedgerCaptureTable.isWireKnownPause(a.capture) else {
                    return "Invariant (c): Paused active A lacks known pause capture"
                }
                guard a.isLedgerVerified, !a.controlDelayed, let proofAt = a.verifiedPauseProofAt else {
                    return "Invariant (c): Paused active A lacks verified pause proof in ledger (stale or unverified pause!)"
                }
                if activeEnteredPausedThisStep && (nowMs < proofAt || (nowMs - proofAt) >= Timing.receiverSnapshotMaxAgeMs) {
                    return "Invariant (c): Active A entered .paused using expired pause proof"
                }
                guard let senderEntry = scheduledAlarm(kind: .sender, link: a.id) else {
                    return "Invariant (a): Paused active A lacks scheduled .sender watchdog"
                }
                if senderEntry.alarm.dueMs > satAdd(proofAt, Timing.receiverSenderDeadlineMs) {
                    return "Invariant (a/c): Paused active A .sender dueMs (\(senderEntry.alarm.dueMs)) exceeds verified pause proof (\(proofAt)) + \(Timing.receiverSenderDeadlineMs) ms"
                }

            case .verifying:
                if trackedRoute != nil {
                    return "Invariant (c): Receiver routes audio while active A is .verifying"
                }
                if afterActive.chosen {
                    return "Invariant (d): Verifying active A has chosen == true"
                }
                let hasEffAudio = LedgerCaptureTable.isWireRunning(a.capture)
                    && scheduledAlarm(kind: .audio, link: a.id) != nil
                let hasEffSender = !(a.isLedgerVerified && LedgerCaptureTable.isWireRunning(a.capture))
                    && scheduledAlarm(kind: .sender, link: a.id) != nil
                if !hasEffAudio && !hasEffSender {
                    return "Invariant (a): Verifying active A has no scheduled removal watchdog"
                }

            default:
                return "Invariant (a): Receiver active A in invalid phase \(a.phase)"
            }

            let expectedSelected = isLinkSelectedInLedger(a.id)
            if afterActive.chosen != expectedSelected {
                return "Invariant (d): Receiver active A chosen (\(afterActive.chosen)) != ledger selection (\(expectedSelected))"
            }
            if a.channelOpen && a.committed && a.monitoring {
                if lastPublishedSelected[a.id] != expectedSelected {
                    return "Invariant (d): Receiver active A selection is \(expectedSelected) but last published health was \(String(describing: lastPublishedSelected[a.id]))"
                }
            }
        } else if trackedRoute != nil {
            return "Invariant (c): Receiver still routing \(String(describing: trackedRoute)) with no active link"
        }

        // Control-delayed set matches independent ledger!
        var expectedDelayed: Set<UUID> = []
        if let a = active, a.controlDelayed { expectedDelayed.insert(a.id) }
        if let s = staged, s.controlDelayed { expectedDelayed.insert(s.id) }
        if after.controlDelayedLinks != expectedDelayed {
            return "Receiver controlDelayedLinks (\(after.controlDelayedLinks)) != ledger (\(expectedDelayed))"
        }

        // pending mute request & error match independent ledger!
        if after.pendingMuteRequest != pendingMuteRequest {
            return "Receiver pendingMuteRequest (\(String(describing: after.pendingMuteRequest))) != ledger (\(String(describing: pendingMuteRequest)))"
        }
        if after.lastMuteError != lastMuteError {
            return "Receiver lastMuteError (\(String(describing: after.lastMuteError))) != ledger (\(String(describing: lastMuteError)))"
        }

        return nil
    }
}
