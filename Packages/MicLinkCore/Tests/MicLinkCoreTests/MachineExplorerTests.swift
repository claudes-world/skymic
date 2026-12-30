// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

// MARK: - Random Explorer & Shrinker for SenderMachine, ReceiverMachine, and Both Together

final class MachineExplorerTests: XCTestCase {
    private static var isLongExploreEnabled: Bool {
        let env = ProcessInfo.processInfo.environment["MICLINK_LONG_EXPLORE"]
        return env == "1" || env?.lowercased() == "true"
    }

    private static var isReportOnlyMode: Bool {
        let env = ProcessInfo.processInfo.environment["MICLINK_EXPLORE_REPORT_ONLY"]
        return env == "1" || env?.lowercased() == "true"
    }

    // MARK: - Complete Event Contract Coverage Classification (40 leaf cases across Event / LinkEvent / Control)

    enum EventCoverageKind: String, CaseIterable, Hashable, Sendable {
        // Non-link top-level Event cases (26)
        case start, stop, mute, settings, foreground, permission, pathChanged, capture, startFailed
        case fired, boot, sleep, wake, pairing, listenerFailed, credential, storeFailed
        case offer, cancelled, replied, listener, output, deviceReturned, blackHolePresent, requestMute, publishStateSnapshot, shutdown
        // Non-control LinkEvent cases (10)
        case linkOpened, linkCreated, linkPrepared, linkNegotiated, linkApplied
        case linkAnswerReady, linkTransport, linkChannelOpen, linkPackets, linkClosed
        // Control cases (6)
        case controlState, controlHealth, controlMuteRequest, controlBye, controlPing, controlPong

        static func classify(_ event: Event) -> EventCoverageKind {
            switch event {
            case .start: return .start
            case .stop: return .stop
            case .mute: return .mute
            case .settings: return .settings
            case .foreground: return .foreground
            case .permission: return .permission
            case .pathChanged: return .pathChanged
            case .capture: return .capture
            case .startFailed: return .startFailed
            case .fired: return .fired
            case .boot: return .boot
            case .sleep: return .sleep
            case .wake: return .wake
            case .pairing: return .pairing
            case .listenerFailed: return .listenerFailed
            case .credential: return .credential
            case .storeFailed: return .storeFailed
            case .offer: return .offer
            case .cancelled: return .cancelled
            case .replied: return .replied
            case .listener: return .listener
            case .output: return .output
            case .deviceReturned: return .deviceReturned
            case .blackHolePresent: return .blackHolePresent
            case .requestMute: return .requestMute
            case .publishStateSnapshot: return .publishStateSnapshot
            case .shutdown: return .shutdown
            case let .link(_, _, linkEvent):
                switch linkEvent {
                case .opened: return .linkOpened
                case .created: return .linkCreated
                case .prepared: return .linkPrepared
                case .negotiated: return .linkNegotiated
                case .applied: return .linkApplied
                case .answerReady: return .linkAnswerReady
                case .transport: return .linkTransport
                case .channelOpen: return .linkChannelOpen
                case .packets: return .linkPackets
                case .closed: return .linkClosed
                case let .control(ctrl):
                    switch ctrl {
                    case .state: return .controlState
                    case .health: return .controlHealth
                    case .muteRequest: return .controlMuteRequest
                    case .bye: return .controlBye
                    case .ping: return .controlPing
                    case .pong: return .controlPong
                    }
                }
            }
        }
    }

    // MARK: - Epoch-Scoped Link Key for Fair Healthy-Phase Readiness Tracking

    private struct LinkKey: Hashable, Sendable {
        let epoch: UInt64
        let id: UUID
    }

    // MARK: - Single-Machine Sender Action Model (Recordable & Shrinkable)

    enum SenderAction: Equatable, Sendable {
        case advanceLifecycle // advances the next legal progress step for staged/active so deep states are heavily explored
        case start(validRev: Bool)
        case stop
        case shutdown
        case mute(Bool)
        case publishStateSnapshot(target: Int, staleEpoch: Bool)
        case settings(voiceProcessingOn: Bool, bluetoothMic: Bool)
        case foreground(Bool)
        case permission(staleEpoch: Bool, granted: Bool)
        case pathChanged
        case capture(staleEpoch: Bool, stateKind: Int)
        case startFailed(staleEpoch: Bool)
        case credential(kind: Int) // 0=rev1, 1=rev2, 2=nil
        case storeFailed
        case linkOpened(target: Int, staleEpoch: Bool, success: Bool, failureIdx: Int)
        case linkCreated(target: Int, staleEpoch: Bool, success: Bool, failureIdx: Int)
        case linkPrepared(target: Int, staleEpoch: Bool, validSDP: Bool, success: Bool, failureIdx: Int)
        case linkNegotiated(target: Int, staleEpoch: Bool, validSDP: Bool, success: Bool, failureIdx: Int)
        case linkApplied(target: Int, staleEpoch: Bool, success: Bool, failureIdx: Int)
        case linkTransport(target: Int, staleEpoch: Bool, ice: Bool, dtls: Bool, boundaryKind: Int)
        case linkChannelOpen(target: Int, staleEpoch: Bool)
        case linkHealth(target: Int, staleEpoch: Bool, seqKind: Int, ackKind: Int, rxKind: Int, selected: Bool, output: Bool)
        case linkMuteRequest(target: Int, staleEpoch: Bool, seqKind: Int, idKind: Int, muted: Bool)
        case linkBye(target: Int, staleEpoch: Bool, seqKind: Int, reasonIdx: Int)
        case linkPong(target: Int, staleEpoch: Bool, seqKind: Int)
        case linkWrongControl(target: Int, staleEpoch: Bool, isPing: Bool)
        case linkReceiverOnly(target: Int, staleEpoch: Bool, kind: Int) // 0=.answerReady, 1=.packets
        case linkClosed(target: Int, staleEpoch: Bool, failureIdx: Int)
        case fireScheduled(index: Int, timingKind: Int) // 0=due, 1=early, 2=late
        case fireStaleAlarm(index: Int, wrongEpoch: Bool)
        case receiverOnlyEvent(kind: Int) // 0...10 covering all 11 receiver-only top-level Event cases
    }

    struct SenderStep: Equatable, Sendable {
        let deltaMs: UInt64
        let action: SenderAction
    }

    // MARK: - Single-Machine Receiver Action Model (Recordable & Shrinkable)

    enum ReceiverAction: Equatable, Sendable {
        case advanceLifecycle // advances the next legal progress step for staged/active so deep states are heavily explored
        case boot(port: UInt16)
        case sleep
        case wake
        case shutdown
        case pathChanged
        case pairing(Bool)
        case listenerFailed(staleToken: Bool)
        case listenerResult(staleToken: Bool, stateKind: Int, invalidKind: Int)
        case credential(kind: Int) // 0=rev1, 1=rev2, 2=nil
        case storeFailed
        case offer(peerKind: Int, revKind: Int, sessionKind: Int, boundaryValid: Bool, sdpValid: Bool)
        case cancelled(staleTicket: Bool)
        case replied(target: Int, staleTicket: Bool, success: Bool)
        case output(staleToken: Bool, stateKind: Int)
        case deviceReturned
        case blackHolePresent(Bool)
        case requestMute(Bool)
        case linkCreated(target: Int, staleEpoch: Bool, success: Bool, failureIdx: Int)
        case linkAnswerReady(target: Int, staleEpoch: Bool, staleTicket: Bool, revKind: Int, validSDP: Bool, success: Bool, failureIdx: Int)
        case linkTransport(target: Int, staleEpoch: Bool, ice: Bool, dtls: Bool, boundaryKind: Int)
        case linkChannelOpen(target: Int, staleEpoch: Bool)
        case linkState(target: Int, staleEpoch: Bool, seqKind: Int, ackKind: Int, captureKind: Int, muted: Bool)
        case linkBye(target: Int, staleEpoch: Bool, seqKind: Int)
        case linkPing(target: Int, staleEpoch: Bool, seqKind: Int)
        case linkWrongControl(target: Int, staleEpoch: Bool, kind: Int)
        case linkSenderOnly(target: Int, staleEpoch: Bool, kind: Int) // 0=.opened, 1=.prepared, 2=.negotiated, 3=.applied
        case linkPackets(target: Int, staleEpoch: Bool, rxKind: Int)
        case linkClosed(target: Int, staleEpoch: Bool, failureIdx: Int)
        case fireScheduled(index: Int, timingKind: Int)
        case fireStaleAlarm(index: Int, wrongEpoch: Bool)
        case senderOnlyEvent(kind: Int) // 0...5 covering all 6 sender-only top-level Event cases
    }

    struct ReceiverStep: Equatable, Sendable {
        let deltaMs: UInt64
        let action: ReceiverAction
    }

    // MARK: - Helpers

    private static let allFailures: [SignalFailure] = [
        .plainBusy, .plainVersion, .notRecognised, .badTag, .malformed, .timeout,
        .busy, .noCandidate, .unavailable, .cancelled, .internalError, .boundaryViolation,
    ]

    private static let allCaptureEvents: [CaptureEvent] = [
        .off,
        .starting,
        .recovering,
        .running,
        .interrupted,
        .noInputAvailable,
        .microphoneCoveredOrMuted,
        .needsForeground,
        .permissionDenied,
        .needsUserStart,
        .hardwareFailure(CaptureFailure(category: .hardwareError)),
    ]

    private static let allReceiverWireCaptures: [String] = [
        "running",
        "starting",
        "recovering",
        "interrupted",
        "noInputAvailable",
        "microphoneCoveredOrMuted",
        "needsForeground",
        "off",
        "permissionDenied",
        "needsUserStart",
        "hardwareFailure",
        "bogusState",
    ]

    private static let byeReasons = ["stop", "sleep", "revoked", "close"]

    static func failureCategory(from message: String) -> String {
        let withoutTime = message.replacingOccurrences(
            of: #"t=\d+ms "#,
            with: "",
            options: .regularExpression
        )
        let withoutEvent = withoutTime.replacingOccurrences(
            of: #" \[event=.*$"#,
            with: "",
            options: .regularExpression
        )
        let withoutUUID = withoutEvent.replacingOccurrences(
            of: #"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}"#,
            with: "<UUID>",
            options: .regularExpression
        )
        let withoutNums = withoutUUID.replacingOccurrences(
            of: #"\(\d+\)"#,
            with: "(<N>)",
            options: .regularExpression
        )
        let withoutAlarms = withoutNums.replacingOccurrences(
            of: #"alarms=\[.*\]"#,
            with: "alarms=[...]",
            options: .regularExpression
        )
        return String(withoutAlarms.prefix(160))
    }

    // MARK: - Sender Generator, Evaluator & Shrinker

    static func generateSenderSteps(seed: UInt64) -> [SenderStep] {
        var rng = SeededRNG(seed: seed)
        var steps: [SenderStep] = []

        // 90% start in foreground with rev1 & start; 15% exercise suspended-permission races
        // (resign active, mute, settings change before grant); 60% warm up into active/verifying.
        if rng.nextInt(in: 0...9) < 9 {
            steps.append(SenderStep(deltaMs: 0, action: .foreground(true)))
            steps.append(SenderStep(deltaMs: 0, action: .credential(kind: 0)))
            if rng.nextInt(in: 0...4) == 0 {
                steps.append(SenderStep(deltaMs: 0, action: .mute(true)))
                steps.append(SenderStep(deltaMs: 0, action: .settings(voiceProcessingOn: true, bluetoothMic: rng.nextInt(in: 0...1) == 0)))
            }
            steps.append(SenderStep(deltaMs: 0, action: .start(validRev: true)))
            if rng.nextInt(in: 0...6) == 0 {
                // Suspended-permission race: resign active, toggle mute/settings; half the time re-activate
                // while permission is STILL pending (exercising .checkPermissionStatus recovery), otherwise grant while inactive!
                steps.append(SenderStep(deltaMs: 2, action: .foreground(false)))
                steps.append(SenderStep(deltaMs: 2, action: .mute(rng.nextInt(in: 0...1) == 0)))
                steps.append(SenderStep(deltaMs: 2, action: .settings(voiceProcessingOn: rng.nextInt(in: 0...1) == 0, bluetoothMic: rng.nextInt(in: 0...1) == 0)))
                if rng.nextInt(in: 0...1) == 0 {
                    steps.append(SenderStep(deltaMs: 2, action: .foreground(true)))
                    if rng.nextInt(in: 0...2) > 0 {
                        steps.append(SenderStep(deltaMs: 2, action: .permission(staleEpoch: false, granted: true)))
                    }
                } else {
                    steps.append(SenderStep(deltaMs: 2, action: .permission(staleEpoch: false, granted: true)))
                    if rng.nextInt(in: 0...2) > 0 {
                        steps.append(SenderStep(deltaMs: 2, action: .foreground(true)))
                    }
                }
            } else if rng.nextInt(in: 0...9) < 8 {
                steps.append(SenderStep(deltaMs: 5, action: .permission(staleEpoch: false, granted: true)))
                steps.append(SenderStep(deltaMs: 10, action: .capture(staleEpoch: false, stateKind: 3))) // .running
                let warmupRoll = rng.nextInt(in: 0...9)
                if warmupRoll < 5 {
                    let warmup = Int(rng.nextInt(in: 4...9))
                    for _ in 0..<warmup {
                        steps.append(SenderStep(deltaMs: 15, action: .advanceLifecycle))
                    }
                } else if warmupRoll == 5 {
                    // control-channel provenance callback-order exploration: reach .applying, then exercise channelOpen-first
                    // (before positive transport) OR pre-channelOpen control followed by channelOpen + apply.
                    for _ in 0..<4 {
                        steps.append(SenderStep(deltaMs: 15, action: .advanceLifecycle))
                    }
                    let callbackOrderMode = rng.nextInt(in: 0...2)
                    if callbackOrderMode == 0 {
                        // channelOpen -> applied -> bye("revoked") with NO prior positive transport!
                        steps.append(SenderStep(deltaMs: 5, action: .linkChannelOpen(target: 1, staleEpoch: false)))
                        steps.append(SenderStep(deltaMs: 5, action: .advanceLifecycle)) // applied
                        steps.append(SenderStep(deltaMs: 5, action: .linkBye(target: 1, staleEpoch: false, seqKind: 1, reasonIdx: 2)))
                    } else if callbackOrderMode == 1 {
                        // channelOpen -> bye("revoked") during .applying -> applied (no prior transport)!
                        steps.append(SenderStep(deltaMs: 5, action: .linkChannelOpen(target: 1, staleEpoch: false)))
                        steps.append(SenderStep(deltaMs: 5, action: .linkBye(target: 1, staleEpoch: false, seqKind: 1, reasonIdx: 2)))
                        steps.append(SenderStep(deltaMs: 5, action: .advanceLifecycle)) // applied
                    } else {
                        // Pre-channelOpen bye("revoked") during .applying -> channelOpen -> applied!
                        if rng.nextInt(in: 0...1) == 0 {
                            steps.append(SenderStep(deltaMs: 5, action: .linkTransport(target: 1, staleEpoch: false, ice: true, dtls: true, boundaryKind: 1)))
                        }
                        steps.append(SenderStep(deltaMs: 5, action: .linkBye(target: 1, staleEpoch: false, seqKind: 1, reasonIdx: 2)))
                        steps.append(SenderStep(deltaMs: 5, action: .linkChannelOpen(target: 1, staleEpoch: false)))
                        steps.append(SenderStep(deltaMs: 5, action: .advanceLifecycle)) // applied
                    }
                }
            }
        }

        let count = Int(rng.nextInt(in: 20...50))
        for _ in 0..<count {
            let delta = rng.nextInt(in: 0...700)
            let roll = rng.nextInt(in: 0...99)
            let action: SenderAction
            switch roll {
            case 0...21:
                action = .advanceLifecycle
            case 22...31:
                // Arbitrary / out-of-order / duplicate / failure lifecycle events.
                let sub = rng.nextInt(in: 0...4)
                let target = Int(rng.nextInt(in: 0...2))
                let stale = rng.nextInt(in: 0...14) == 0
                let success = rng.nextInt(in: 0...9) < 6
                let failIdx = Int(rng.nextInt(in: 0...UInt64(allFailures.count - 1)))
                switch sub {
                case 0: action = .linkOpened(target: target, staleEpoch: stale, success: success, failureIdx: failIdx)
                case 1: action = .linkCreated(target: target, staleEpoch: stale, success: success, failureIdx: failIdx)
                case 2: action = .linkPrepared(target: target, staleEpoch: stale, validSDP: rng.nextInt(in: 0...9) > 0, success: success, failureIdx: failIdx)
                case 3: action = .linkNegotiated(target: target, staleEpoch: stale, validSDP: rng.nextInt(in: 0...9) > 0, success: success, failureIdx: failIdx)
                default: action = .linkApplied(target: target, staleEpoch: stale, success: success, failureIdx: failIdx)
                }
            case 32...44:
                let target = Int(rng.nextInt(in: 0...2))
                let stale = rng.nextInt(in: 0...14) == 0
                let bRoll = rng.nextInt(in: 0...19)
                let boundaryKind: Int
                if bRoll < 8 { boundaryKind = 1 }
                else if bRoll < 17 { boundaryKind = 0 }
                else if bRoll == 17 { boundaryKind = 2 }
                else if bRoll == 18 { boundaryKind = 3 }
                else { boundaryKind = 4 }
                action = .linkTransport(
                    target: target,
                    staleEpoch: stale,
                    ice: rng.nextInt(in: 0...4) > 0,
                    dtls: rng.nextInt(in: 0...4) > 0,
                    boundaryKind: boundaryKind
                )
            case 45...49:
                action = .linkChannelOpen(target: Int(rng.nextInt(in: 0...2)), staleEpoch: rng.nextInt(in: 0...14) == 0)
            case 50...66:
                // Health control messages (selected true/false, advancing/same/decreasing rx, fresh/old/future ack).
                let target = Int(rng.nextInt(in: 0...2))
                let stale = rng.nextInt(in: 0...14) == 0
                let seqKind = rng.nextInt(in: 0...9) < 8 ? 1 : (rng.nextInt(in: 0...1) == 0 ? 0 : 2)
                let ackRoll = rng.nextInt(in: 0...9)
                let ackKind = ackRoll < 6 ? 1 : (ackRoll < 8 ? 2 : (ackRoll == 8 ? 0 : 3))
                let rxRoll = rng.nextInt(in: 0...9)
                let rxKind = rxRoll < 6 ? 1 : (rxRoll < 9 ? 0 : 2)
                let selected = rng.nextInt(in: 0...9) < 4
                let output = rng.nextInt(in: 0...4) > 0
                action = .linkHealth(target: target, staleEpoch: stale, seqKind: seqKind, ackKind: ackKind, rxKind: rxKind, selected: selected, output: output)
            case 67...77:
                let cRoll = rng.nextInt(in: 0...19)
                let stateKind: Int
                if cRoll < 6 { stateKind = 3 }
                else if cRoll < 18 {
                    let pauses = [1, 2, 4, 5, 6, 7]
                    stateKind = pauses[Int(rng.nextInt(in: 0...UInt64(pauses.count - 1)))]
                } else {
                    let terms = [0, 8, 9, 10]
                    stateKind = terms[Int(rng.nextInt(in: 0...UInt64(terms.count - 1)))]
                }
                action = .capture(staleEpoch: rng.nextInt(in: 0...14) == 0, stateKind: stateKind)
            case 78...88:
                if rng.nextInt(in: 0...4) == 0 {
                    action = .fireStaleAlarm(index: Int(rng.nextInt(in: 0...7)), wrongEpoch: rng.nextInt(in: 0...2) == 0)
                } else {
                    let tRoll = rng.nextInt(in: 0...9)
                    let timingKind = tRoll < 6 ? 0 : (tRoll < 8 ? 1 : 2)
                    action = .fireScheduled(index: Int(rng.nextInt(in: 0...7)), timingKind: timingKind)
                }
            case 89...91:
                action = .pathChanged
            case 92...93:
                let sub = rng.nextInt(in: 0...2)
                if sub == 0 {
                    action = .mute(rng.nextInt(in: 0...1) == 0)
                } else if sub == 1 {
                    action = .publishStateSnapshot(target: Int(rng.nextInt(in: 0...2)), staleEpoch: rng.nextInt(in: 0...4) == 0)
                } else {
                    action = .settings(voiceProcessingOn: rng.nextInt(in: 0...1) == 0, bluetoothMic: rng.nextInt(in: 0...1) == 0)
                }
            case 94:
                if rng.nextInt(in: 0...1) == 0 {
                    action = .foreground(rng.nextInt(in: 0...1) == 0)
                } else {
                    action = .permission(staleEpoch: rng.nextInt(in: 0...9) == 0, granted: rng.nextInt(in: 0...4) > 0)
                }
            case 95...96:
                let target = Int(rng.nextInt(in: 0...2))
                let sub = rng.nextInt(in: 0...6)
                if sub == 0 {
                    action = .linkClosed(target: target, staleEpoch: rng.nextInt(in: 0...14) == 0, failureIdx: Int(rng.nextInt(in: 0...UInt64(allFailures.count - 1))))
                } else if sub == 1 {
                    action = .linkBye(target: target, staleEpoch: false, seqKind: 1, reasonIdx: Int(rng.nextInt(in: 0...3)))
                } else if sub == 2 {
                    action = .linkPong(target: target, staleEpoch: false, seqKind: Int(rng.nextInt(in: 0...2)))
                } else if sub == 3 {
                    action = .linkMuteRequest(target: target, staleEpoch: rng.nextInt(in: 0...14) == 0, seqKind: Int(rng.nextInt(in: 0...2)), idKind: Int(rng.nextInt(in: 0...3)), muted: rng.nextInt(in: 0...1) == 0)
                } else if sub == 4 {
                    action = .linkWrongControl(target: target, staleEpoch: false, isPing: rng.nextInt(in: 0...1) == 0)
                } else {
                    action = .linkReceiverOnly(target: target, staleEpoch: rng.nextInt(in: 0...14) == 0, kind: Int(rng.nextInt(in: 0...1)))
                }
            case 97:
                let sub = rng.nextInt(in: 0...5)
                if sub == 0 { action = .credential(kind: Int(rng.nextInt(in: 0...2))) }
                else if sub == 1 { action = .start(validRev: rng.nextInt(in: 0...1) == 0) }
                else if sub == 2 { action = .storeFailed }
                else if sub == 3 { action = .startFailed(staleEpoch: rng.nextInt(in: 0...3) == 0) }
                else if sub == 4 { action = .stop }
                else { action = rng.nextInt(in: 0...3) == 0 ? .shutdown : .stop }
            default:
                // 2% dedicated to all 13 receiver-only top-level Event cases so every case has strong coverage.
                action = .receiverOnlyEvent(kind: Int(rng.nextInt(in: 0...12)))
            }
            steps.append(SenderStep(deltaMs: delta, action: action))
        }
        return steps
    }

    static func evaluateSenderSteps(_ steps: [SenderStep]) -> String? {
        evaluateSenderSteps(steps, makeMachine: { SenderMachine() })
    }

    static func evaluateSenderSteps<S: InspectableSender>(
        _ steps: [SenderStep],
        makeMachine: () -> S,
        checkInvariants: Bool = true,
        onEvent: (Event) -> Void = { _ in }
    ) -> String? {
        var machine = makeMachine()
        var checker = SenderInvariantChecker()
        var nowMs: UInt64 = 1_000
        let uuids = DeterministicUUIDs()
        var scheduled: [(epoch: UInt64, alarm: Alarm)] = []
        var staleAlarms: [(epoch: UInt64, alarm: Alarm)] = []
        var closedLinkIDs: [UUID] = []
        var everStarted = false
        var shutdownSent = false

        // Independent outstanding-effects & readiness ledger for Phase 2 (answers emitted effects ONLY).
        // All link readiness and control state is keyed by (epoch, linkID), and stale callbacks are rejected.
        var activeRunEpoch: UInt64? = nil
        var knownForeground = false
        var knownMuted = false
        var knownCapture: CaptureEvent = .off
        var pendingPermissionEpoch: UInt64? = nil
        var pendingStartEpoch: UInt64? = nil
        var pendingRetryCaptureEpoch: UInt64? = nil
        var outstandingOpen: [LinkKey] = []
        var outstandingCreate: [LinkKey] = []
        var outstandingPrepare: [LinkKey] = []
        var outstandingNegotiate: [LinkKey] = []
        var outstandingApplyAnswer: [LinkKey] = []
        var createdLinks: Set<LinkKey> = []
        var appliedLinks: [LinkKey] = []
        var verifiedLinks: Set<LinkKey> = []
        var channelOpenLinks: Set<LinkKey> = []
        var sentStates: [LinkKey: [(seq: UInt64, sentAtMs: UInt64)]] = [:]
        var highestHealthSeqSent: [LinkKey: UInt64] = [:]
        var highestHealthRxSent: [LinkKey: UInt64] = [:]

        func clearLinkTracking(_ key: LinkKey) {
            outstandingOpen.removeAll { $0 == key }
            outstandingCreate.removeAll { $0 == key }
            outstandingPrepare.removeAll { $0 == key }
            outstandingNegotiate.removeAll { $0 == key }
            outstandingApplyAnswer.removeAll { $0 == key }
            createdLinks.remove(key)
            appliedLinks.removeAll { $0 == key }
            verifiedLinks.remove(key)
            channelOpenLinks.remove(key)
            sentStates.removeValue(forKey: key)
            highestHealthSeqSent.removeValue(forKey: key)
            highestHealthRxSent.removeValue(forKey: key)
        }

        func clearEpochTracking(_ ep: UInt64) {
            if activeRunEpoch == ep { activeRunEpoch = nil }
            if pendingPermissionEpoch == ep { pendingPermissionEpoch = nil }
            if pendingStartEpoch == ep { pendingStartEpoch = nil }
            if pendingRetryCaptureEpoch == ep { pendingRetryCaptureEpoch = nil }
            outstandingOpen.removeAll { $0.epoch == ep }
            outstandingCreate.removeAll { $0.epoch == ep }
            outstandingPrepare.removeAll { $0.epoch == ep }
            outstandingNegotiate.removeAll { $0.epoch == ep }
            outstandingApplyAnswer.removeAll { $0.epoch == ep }
            createdLinks = createdLinks.filter { $0.epoch != ep }
            appliedLinks.removeAll { $0.epoch == ep }
            verifiedLinks = verifiedLinks.filter { $0.epoch != ep }
            channelOpenLinks = channelOpenLinks.filter { $0.epoch != ep }
            for key in Array(sentStates.keys) where key.epoch == ep { sentStates.removeValue(forKey: key) }
            for key in Array(highestHealthSeqSent.keys) where key.epoch == ep { highestHealthSeqSent.removeValue(forKey: key) }
            for key in Array(highestHealthRxSent.keys) where key.epoch == ep { highestHealthRxSent.removeValue(forKey: key) }
        }

        func applyEffects(_ effects: [Effect]) {
            for eff in effects {
                switch eff {
                case let .requestPermission(ep):
                    activeRunEpoch = ep
                    pendingPermissionEpoch = ep
                    knownCapture = .off
                case let .checkPermissionStatus(ep):
                    if activeRunEpoch == ep {
                        pendingPermissionEpoch = ep
                    }
                case let .start(ep, _, _):
                    activeRunEpoch = ep
                    pendingStartEpoch = ep
                    knownCapture = .off
                case let .stop(ep):
                    clearEpochTracking(ep)
                case let .retryCapture(ep):
                    if activeRunEpoch == ep {
                        pendingRetryCaptureEpoch = ep
                    }
                case let .arm(ep, alarm):
                    scheduled.append((ep, alarm))
                case let .cancel(ep, alarm):
                    scheduled.removeAll { $0.epoch == ep && $0.alarm == alarm }
                    if staleAlarms.count < 16 { staleAlarms.append((ep, alarm)) }
                case let .link(ep, id, linkEff):
                    let key = LinkKey(epoch: ep, id: id)
                    switch linkEff {
                    case .open:
                        outstandingOpen.append(key)
                    case .create:
                        createdLinks.insert(key)
                        outstandingCreate.append(key)
                    case .prepare:
                        outstandingPrepare.append(key)
                    case .negotiate:
                        outstandingNegotiate.append(key)
                    case .applyAnswer:
                        outstandingApplyAnswer.append(key)
                    case let .send(.state(seq, _, _, _, _)):
                        sentStates[key, default: []].append((seq, nowMs))
                    case .close:
                        if closedLinkIDs.count < 16 { closedLinkIDs.append(id) }
                        clearLinkTracking(key)
                    default:
                        break
                    }
                default:
                    break
                }
            }
        }

        func recordEventForOutstanding(_ event: Event) {
            switch event {
            case let .foreground(fg):
                knownForeground = fg
            case let .mute(m):
                knownMuted = m
            case let .permission(ep, _):
                guard let runEp = activeRunEpoch, ep == runEp else { return }
                if pendingPermissionEpoch == ep { pendingPermissionEpoch = nil }
            case let .capture(ep, newCapture):
                // Reject stale-epoch capture callbacks.
                guard let runEp = activeRunEpoch, ep == runEp else { return }
                if pendingStartEpoch == ep { pendingStartEpoch = nil }
                if pendingRetryCaptureEpoch == ep { pendingRetryCaptureEpoch = nil }
                knownCapture = newCapture
            case let .startFailed(ep, _):
                guard let runEp = activeRunEpoch, ep == runEp else { return }
                if pendingStartEpoch == ep { pendingStartEpoch = nil }
            case .pathChanged:
                guard let runEp = activeRunEpoch else { return }
                verifiedLinks = verifiedLinks.filter { $0.epoch != runEp }
            case let .link(ep, id, linkEv):
                // Reject stale-epoch link callbacks completely so readiness is never polluted.
                guard let runEp = activeRunEpoch, ep == runEp else { return }
                let key = LinkKey(epoch: ep, id: id)
                switch linkEv {
                case .opened:
                    outstandingOpen.removeAll { $0 == key }
                case .created:
                    outstandingCreate.removeAll { $0 == key }
                case .prepared:
                    outstandingPrepare.removeAll { $0 == key }
                case .negotiated:
                    outstandingNegotiate.removeAll { $0 == key }
                case let .applied(res):
                    let hadOutstanding = outstandingApplyAnswer.contains(key)
                    outstandingApplyAnswer.removeAll { $0 == key }
                    if hadOutstanding, case .success = res, !appliedLinks.contains(key) {
                        appliedLinks.append(key)
                    }
                case let .transport(ice, dtls, sel):
                    // Sender ignores .transport while in .opening or on unknown/closed links.
                    guard createdLinks.contains(key) else { return }
                    if ice && dtls && sel == TestFixtures.boundary {
                        verifiedLinks.insert(key)
                    } else {
                        verifiedLinks.remove(key)
                    }
                case .channelOpen:
                    // Sender ignores .channelOpen while in .opening or on unknown/closed links.
                    guard createdLinks.contains(key) else { return }
                    channelOpenLinks.insert(key)
                case let .control(ctrl):
                    // only post-.channelOpen controls on committed (applied) or currently applying links are accepted/buffered.
                    guard channelOpenLinks.contains(key),
                          (appliedLinks.contains(key) || outstandingApplyAnswer.contains(key))
                    else { return }
                    switch ctrl {
                    case let .health(seq, _, rx, _, _):
                        guard seq > 0, seq > (highestHealthSeqSent[key] ?? 0) else { return }
                        guard rx >= (highestHealthRxSent[key] ?? 0) else { return }
                        highestHealthSeqSent[key] = seq
                        highestHealthRxSent[key] = rx
                    case let .muteRequest(seq, _, _, _):
                        guard seq > 0, seq > (highestHealthSeqSent[key] ?? 0) else { return }
                        highestHealthSeqSent[key] = seq
                    case let .bye(seq, _):
                        guard seq > 0, seq > (highestHealthSeqSent[key] ?? 0) else { return }
                        highestHealthSeqSent[key] = seq
                    case let .pong(seq, _):
                        guard seq > 0, seq > (highestHealthSeqSent[key] ?? 0) else { return }
                        highestHealthSeqSent[key] = seq
                    case .state, .ping:
                        break
                    }
                default:
                    break
                }
            default:
                break
            }
        }

        func doStep(_ event: Event, at t: UInt64, recordCoverage: Bool = false) -> String? {
            nowMs = max(nowMs, t)
            if recordCoverage {
                onEvent(event)
            }
            recordEventForOutstanding(event)
            let effects = machine.step(event, nowMs: nowMs, newID: uuids.next)
            applyEffects(effects)
            if checkInvariants {
                if let v = checker.check(event: event, nowMs: nowMs, after: machine, effects: effects) {
                    return "t=\(nowMs)ms \(v) [event=\(event)]"
                }
            }
            return nil
        }

        func earliestDueAlarmIndex(upTo limitMs: UInt64) -> Int? {
            var best: Int?
            for (i, item) in scheduled.enumerated() where item.alarm.dueMs <= limitMs {
                if let bi = best {
                    let b = scheduled[bi].alarm
                    if item.alarm.dueMs < b.dueMs || (item.alarm.dueMs == b.dueMs && item.alarm.token < b.token) {
                        best = i
                    }
                } else {
                    best = i
                }
            }
            return best
        }

        func drainDueAlarms(upTo limitMs: UInt64) -> String? {
            while let di = earliestDueAlarmIndex(upTo: limitMs) {
                let item = scheduled.remove(at: di)
                if let v = doStep(.fired(epoch: item.epoch, item.alarm), at: max(nowMs, item.alarm.dueMs)) {
                    return v
                }
            }
            return nil
        }

        func resolveTarget(_ target: Int) -> (id: UUID, slot: Slot?) {
            switch target {
            case 0:
                if let a = machine.state.active { return (a.id, a) }
                if let b = machine.state.staged { return (b.id, b) }
            case 1:
                if let b = machine.state.staged { return (b.id, b) }
                if let a = machine.state.active { return (a.id, a) }
            default:
                if let old = closedLinkIDs.last { return (old, nil) }
            }
            return (uuids.next(), nil)
        }

        for step in steps {
            let targetTime = nowMs + step.deltaMs
            var overrideTime = targetTime
            let event: Event

            switch step.action {
            case .advanceLifecycle:
                guard machine.state.wanted else { continue }
                let ep = machine.state.epoch
                if let op = outstandingOpen.first {
                    event = .link(epoch: op.epoch, id: op.id, .opened(.success(TestFixtures.boundary)))
                } else if let op = outstandingCreate.first {
                    event = .link(epoch: op.epoch, id: op.id, .created(.success(())))
                } else if let op = outstandingPrepare.first {
                    event = .link(epoch: op.epoch, id: op.id, .prepared(.success(TestFixtures.offerSDP)))
                } else if let op = outstandingNegotiate.first {
                    event = .link(epoch: op.epoch, id: op.id, .negotiated(.success(TestFixtures.answerSDP)))
                } else if let op = outstandingApplyAnswer.first {
                    event = .link(epoch: op.epoch, id: op.id, .applied(.success(())))
                } else if let staged = machine.state.staged, appliedLinks.contains(LinkKey(epoch: ep, id: staged.id)) {
                    let key = LinkKey(epoch: ep, id: staged.id)
                    if !verifiedLinks.contains(key) {
                        event = .link(epoch: ep, id: staged.id, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary))
                    } else if !channelOpenLinks.contains(key) {
                        event = .link(epoch: ep, id: staged.id, .channelOpen)
                    } else if let latestSent = sentStates[key]?.last {
                        let nextSeq = max(highestHealthSeqSent[key] ?? 0, staged.seen) + 1
                        let nextRx = max(highestHealthRxSent[key] ?? 0, staged.rx) + 1
                        event = .link(epoch: ep, id: staged.id, .control(.health(seq: nextSeq, ack: latestSent.seq, rx: nextRx, selected: true, output: true)))
                    } else {
                        continue
                    }
                } else if let active = machine.state.active, appliedLinks.contains(LinkKey(epoch: ep, id: active.id)) {
                    let key = LinkKey(epoch: ep, id: active.id)
                    if !verifiedLinks.contains(key) {
                        event = .link(epoch: ep, id: active.id, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary))
                    } else if let latestSent = sentStates[key]?.last {
                        let nextSeq = max(highestHealthSeqSent[key] ?? 0, active.seen) + 1
                        let nextRx = max(highestHealthRxSent[key] ?? 0, active.rx) + 1
                        event = .link(epoch: ep, id: active.id, .control(.health(seq: nextSeq, ack: latestSent.seq, rx: nextRx, selected: true, output: true)))
                    } else {
                        continue
                    }
                } else if let retryIdx = scheduled.firstIndex(where: { $0.alarm.kind == .retry }) {
                    let item = scheduled.remove(at: retryIdx)
                    overrideTime = max(nowMs, item.alarm.dueMs)
                    event = .fired(epoch: item.epoch, item.alarm)
                } else if let permEp = pendingPermissionEpoch {
                    event = .permission(permEp, granted: true)
                } else if let startEp = pendingStartEpoch {
                    event = .capture(startEp, .running)
                } else if let retryEp = pendingRetryCaptureEpoch {
                    event = .capture(retryEp, .running)
                } else if !machine.state.captureStarted && machine.state.permission == .granted && !machine.state.foreground {
                    event = .foreground(true)
                } else if machine.state.captureStarted && machine.state.capture != .running && machine.state.capture != .needsForeground {
                    event = .capture(ep, .running)
                } else {
                    continue
                }
            case let .start(validRev):
                let rev = validRev ? (machine.state.revision ?? TestFixtures.revision1) : TestFixtures.revision2
                event = .start(TestFixtures.peerID, revision: rev)
                if !machine.state.wanted && machine.state.foreground && machine.state.revision == rev {
                    everStarted = true
                }
            case .stop:
                event = .stop
            case .shutdown:
                shutdownSent = true
                event = .shutdown
            case let .mute(m):
                event = .mute(m)
            case let .publishStateSnapshot(target, staleEpoch):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .publishStateSnapshot(epoch: ep, linkID: id)
            case let .settings(vpOn, btMic):
                event = .settings(CaptureSettings(voiceProcessing: vpOn ? .on : .off, bluetoothMic: btMic))
            case let .foreground(fg):
                event = .foreground(fg)
            case let .permission(staleEpoch, granted):
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .permission(ep, granted: granted)
            case .pathChanged:
                event = .pathChanged
            case let .capture(staleEpoch, stateKind):
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .capture(ep, allCaptureEvents[stateKind % allCaptureEvents.count])
            case let .startFailed(staleEpoch):
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .startFailed(ep, CaptureFailure(category: .audioUnitFailed))
            case let .credential(kind):
                let rev: UUID? = (kind == 0) ? TestFixtures.revision1 : (kind == 1 ? TestFixtures.revision2 : nil)
                event = .credential(active: rev)
            case .storeFailed:
                event = .storeFailed("keychain error")
            case let .linkOpened(target, staleEpoch, success, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let res: Result<LinkBoundary, SignalFailure> = success ? .success(TestFixtures.boundary) : .failure(allFailures[failureIdx % allFailures.count])
                event = .link(epoch: ep, id: id, .opened(res))
            case let .linkCreated(target, staleEpoch, success, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let res: Result<Void, SignalFailure> = success ? .success(()) : .failure(allFailures[failureIdx % allFailures.count])
                event = .link(epoch: ep, id: id, .created(res))
            case let .linkPrepared(target, staleEpoch, validSDP, success, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let res: Result<Data, SignalFailure> = success ? .success(validSDP ? TestFixtures.offerSDP : Data()) : .failure(allFailures[failureIdx % allFailures.count])
                event = .link(epoch: ep, id: id, .prepared(res))
            case let .linkNegotiated(target, staleEpoch, validSDP, success, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let res: Result<Data, SignalFailure> = success ? .success(validSDP ? TestFixtures.answerSDP : Data()) : .failure(allFailures[failureIdx % allFailures.count])
                event = .link(epoch: ep, id: id, .negotiated(res))
            case let .linkApplied(target, staleEpoch, success, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let res: Result<Void, SignalFailure> = success ? .success(()) : .failure(allFailures[failureIdx % allFailures.count])
                event = .link(epoch: ep, id: id, .applied(res))
            case let .linkTransport(target, staleEpoch, ice, dtls, boundaryKind):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let sel: LinkBoundary?
                switch boundaryKind {
                case 1: sel = TestFixtures.boundary
                case 2: sel = TestFixtures.remoteMismatchBoundary
                case 3: sel = TestFixtures.localIPMismatchBoundary
                case 4: sel = TestFixtures.localIndexMismatchBoundary
                default: sel = nil
                }
                event = .link(epoch: ep, id: id, .transport(iceConnected: ice, dtlsConnected: dtls, selected: sel))
            case let .linkChannelOpen(target, staleEpoch):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .link(epoch: ep, id: id, .channelOpen)
            case let .linkHealth(target, staleEpoch, seqKind, ackKind, rxKind, selected, output):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let curSeen = slot?.seen ?? 0
                let seq: UInt64 = (seqKind == 1) ? (curSeen + 1) : (seqKind == 0 ? curSeen : 0)
                let curSent = slot?.sent ?? 0
                let ack: UInt64
                switch ackKind {
                case 1: ack = curSent
                case 2: ack = curSent > 1 ? curSent - 1 : curSent
                case 3: ack = curSent + 5
                default: ack = 0
                }
                let curRx = slot?.rx ?? 0
                let rx: UInt64 = (rxKind == 1) ? (curRx + 1) : (rxKind == 0 ? curRx : (curRx > 0 ? curRx - 1 : 0))
                event = .link(epoch: ep, id: id, .control(.health(seq: seq, ack: ack, rx: rx, selected: selected, output: output)))
            case let .linkMuteRequest(target, staleEpoch, seqKind, idKind, muted):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let curSeen = slot?.seen ?? 0
                let seq: UInt64 = (seqKind == 1) ? (curSeen + 1) : (seqKind == 0 ? curSeen : 0)
                let reqID: UInt64
                switch idKind % 4 {
                case 0: reqID = 1
                case 1: reqID = 2
                case 2: reqID = 5
                default: reqID = 0
                }
                let muteRev: UInt64 = (idKind % 2 == 0) ? machine.state.muteRevision : 0
                event = .link(epoch: ep, id: id, .control(.muteRequest(seq: seq, id: reqID, muted: muted, muteRev: muteRev)))
            case let .linkBye(target, staleEpoch, seqKind, reasonIdx):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let seq: UInt64 = (seqKind == 1) ? ((slot?.seen ?? 0) + 1) : 0
                event = .link(epoch: ep, id: id, .control(.bye(seq: seq, reason: byeReasons[reasonIdx % byeReasons.count])))
            case let .linkPong(target, staleEpoch, seqKind):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let seq: UInt64 = (seqKind == 1) ? ((slot?.seen ?? 0) + 1) : (seqKind == 0 ? (slot?.seen ?? 0) : 0)
                event = .link(epoch: ep, id: id, .control(.pong(seq: seq, ns: 123)))
            case let .linkWrongControl(target, staleEpoch, isPing):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let seq = (slot?.seen ?? 0) + 1
                if isPing {
                    event = .link(epoch: ep, id: id, .control(.ping(seq: seq, ns: 42)))
                } else {
                    event = .link(epoch: ep, id: id, .control(.state(seq: seq, ack: 0, capture: "running", muted: false, muteRev: 0)))
                }
            case let .linkReceiverOnly(target, staleEpoch, kind):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                if kind == 0 {
                    event = .link(epoch: ep, id: id, .answerReady(ticket: uuids.next(), revision: machine.state.revision, .success(TestFixtures.answerSDP)))
                } else {
                    event = .link(epoch: ep, id: id, .packets(1))
                }
            case let .linkClosed(target, staleEpoch, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .link(epoch: ep, id: id, .closed(allFailures[failureIdx % allFailures.count]))
            case let .fireScheduled(index, timingKind):
                guard !scheduled.isEmpty else { continue }
                let idx = index % scheduled.count
                let item = scheduled.remove(at: idx)
                if staleAlarms.count < 16 { staleAlarms.append(item) }
                switch timingKind {
                case 0:
                    overrideTime = max(nowMs, item.alarm.dueMs)
                case 1:
                    overrideTime = item.alarm.dueMs > nowMs + 10 ? (nowMs + (item.alarm.dueMs - nowMs) / 2) : max(nowMs, item.alarm.dueMs)
                default:
                    overrideTime = max(nowMs, item.alarm.dueMs) + 150
                }
                event = .fired(epoch: item.epoch, item.alarm)
            case let .fireStaleAlarm(index, wrongEpoch):
                guard !staleAlarms.isEmpty else { continue }
                let item = staleAlarms[index % staleAlarms.count]
                let ep = wrongEpoch ? item.epoch &+ 7 : item.epoch
                event = .fired(epoch: ep, item.alarm)
            case let .receiverOnlyEvent(kind):
                switch kind % 13 {
                case 0: event = .boot(Timing.defaultPort)
                case 1: event = .sleep
                case 2: event = .wake
                case 3: event = .pairing(true)
                case 4: event = .listenerFailed(1)
                case 5: event = .offer(id: uuids.next(), ticket: uuids.next(), peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP)
                case 6: event = .cancelled(id: uuids.next(), ticket: uuids.next())
                case 7: event = .replied(id: uuids.next(), ticket: uuids.next(), .success(()))
                case 8: event = .listener(token: 1, .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: Timing.defaultPort), invalidLinks: [])
                case 9: event = .output(token: 1, .running)
                case 10: event = .deviceReturned
                case 11: event = .blackHolePresent(false)
                default: event = .requestMute(true)
                }
            }
            if let v = doStep(event, at: overrideTime, recordCoverage: true) {
                return v
            }
        }

        // Phase 2: Strict healthy phase — answers OUTSTANDING EFFECTS ONLY, never invents progress,
        // drains ALL due alarms before judging success, verifies authorized halts, and requires
        // fresh post-heal progress.
        if shutdownSent {
            guard machine.state.isShutdown else {
                return "Shutdown failure: Sender did not enter terminal isShutdown state"
            }
            for probe in [Event.shutdown, .foreground(true), .start(TestFixtures.peerID, revision: TestFixtures.revision1), .mute(true)] {
                if let v = doStep(probe, at: nowMs + 10) { return v }
            }
            return nil
        }
        if machine.state.isShutdown {
            return "Shutdown failure: Sender entered isShutdown without .shutdown event"
        }
        if let v = drainDueAlarms(upTo: nowMs) { return v }
        if !machine.state.wanted {
            if everStarted && checkInvariants {
                guard let cause = checker.lastHaltCause else {
                    return "Liveness failure: Sender halted without an authorized cause"
                }
                if cause != "explicit stop" && cause != "shutdown", (machine.state.message == nil || machine.state.message?.isEmpty == true) {
                    return "Liveness failure: Sender halted (\(cause)) without a reason message"
                }
            }
            return nil
        }

        let healStart = nowMs
        let healDeadline = healStart + 20_000
        var postHealAdvancesByLink: [LinkKey: Int] = [:]

        func isSenderHealed() -> Bool {
            if !machine.state.wanted {
                if !checkInvariants {
                    return machine.state.message != nil && machine.state.message?.isEmpty == false
                }
                guard let cause = checker.lastHaltCause else { return false }
                if cause != "explicit stop" {
                    return machine.state.message != nil && machine.state.message?.isEmpty == false
                }
                return true
            }
            guard let activeID = machine.state.active?.id,
                  let runEp = activeRunEpoch
            else { return false }
            return machine.isConnected
                && machine.isSending(at: nowMs)
                && !machine.isSeeking
                && (postHealAdvancesByLink[LinkKey(epoch: runEp, id: activeID)] ?? 0) >= 2
        }

        func freshSentStateSeq(for key: LinkKey, at timeMs: UInt64) -> UInt64? {
            guard let list = sentStates[key] else { return nil }
            for entry in list.reversed() {
                if timeMs >= entry.sentAtMs && (timeMs - entry.sentAtMs) <= Timing.senderEchoedSnapshotMaxAgeMs {
                    return entry.seq
                }
            }
            return nil
        }

        if !knownForeground || knownCapture == .needsForeground {
            let t = nowMs + 10
            if let v = drainDueAlarms(upTo: t) { return v }
            if let v = doStep(.foreground(true), at: t) { return v }
        }
        if knownMuted {
            let t = nowMs + 10
            if let v = drainDueAlarms(upTo: t) { return v }
            if let v = doStep(.mute(false), at: t) { return v }
        }

        var lastHealthTick = nowMs
        var stepBudget = 0
        while nowMs <= healDeadline && stepBudget < 2_000 {
            stepBudget += 1
            // ALWAYS drain due alarms BEFORE judging success or emitting callbacks.
            if let v = drainDueAlarms(upTo: nowMs) { return v }
            if isSenderHealed() {
                return nil
            }
            if !machine.state.wanted {
                return "Liveness failure: Sender halted during recovery without an authorized cause or message"
            }

            // Answer outstanding effects ONLY (never invent callbacks from internal machine.state!).
            if let ep = pendingPermissionEpoch {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t) { return v }
                if pendingPermissionEpoch == ep {
                    if let v = doStep(.permission(ep, granted: true), at: t) { return v }
                }
                continue
            }
            if let ep = pendingStartEpoch {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t) { return v }
                if pendingStartEpoch == ep {
                    if let v = doStep(.capture(ep, .running), at: t) { return v }
                }
                continue
            }
            if let ep = pendingRetryCaptureEpoch {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t) { return v }
                if pendingRetryCaptureEpoch == ep {
                    if let v = doStep(.capture(ep, .running), at: t) { return v }
                }
                continue
            }
            if let runEp = activeRunEpoch,
               knownCapture != .running && knownCapture != .needsForeground && knownCapture != .off
            {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t) { return v }
                if activeRunEpoch == runEp && knownCapture != .running && knownCapture != .needsForeground && knownCapture != .off {
                    if let v = doStep(.capture(runEp, .running), at: t) { return v }
                }
                continue
            }
            if let op = outstandingOpen.first {
                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t) { return v }
                if outstandingOpen.contains(op) {
                    if let v = doStep(.link(epoch: op.epoch, id: op.id, .opened(.success(TestFixtures.boundary))), at: t) { return v }
                }
                continue
            }
            if let op = outstandingCreate.first {
                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t) { return v }
                if outstandingCreate.contains(op) {
                    if let v = doStep(.link(epoch: op.epoch, id: op.id, .created(.success(()))), at: t) { return v }
                }
                continue
            }
            if let op = outstandingPrepare.first {
                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t) { return v }
                if outstandingPrepare.contains(op) {
                    if let v = doStep(.link(epoch: op.epoch, id: op.id, .prepared(.success(TestFixtures.offerSDP))), at: t) { return v }
                }
                continue
            }
            if let op = outstandingNegotiate.first {
                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t) { return v }
                if outstandingNegotiate.contains(op) {
                    if let v = doStep(.link(epoch: op.epoch, id: op.id, .negotiated(.success(TestFixtures.answerSDP))), at: t) { return v }
                }
                continue
            }
            if let op = outstandingApplyAnswer.first {
                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t) { return v }
                if outstandingApplyAnswer.contains(op) {
                    if let v = doStep(.link(epoch: op.epoch, id: op.id, .applied(.success(()))), at: t) { return v }
                }
                continue
            }

            // Applied links can receive transport verification and channelOpen (keyed by epoch + linkID).
            if let key = appliedLinks.first(where: { !verifiedLinks.contains($0) }) {
                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t) { return v }
                if appliedLinks.contains(key) && !verifiedLinks.contains(key) {
                    if let v = doStep(.link(epoch: key.epoch, id: key.id, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: t) { return v }
                }
                continue
            }
            if let key = appliedLinks.first(where: { verifiedLinks.contains($0) && !channelOpenLinks.contains($0) }) {
                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t) { return v }
                if appliedLinks.contains(key) && !channelOpenLinks.contains(key) {
                    if let v = doStep(.link(epoch: key.epoch, id: key.id, .channelOpen), at: t) { return v }
                }
                continue
            }

            // Either fire the earliest scheduled alarm or deliver a healthy health report echoing a real emitted state.
            let nextHealthTime = max(nowMs + 20, lastHealthTick + 250)
            var earliestIdx: Int?
            for (i, item) in scheduled.enumerated() {
                if let bi = earliestIdx {
                    let b = scheduled[bi].alarm
                    if item.alarm.dueMs < b.dueMs || (item.alarm.dueMs == b.dueMs && item.alarm.token < b.token) {
                        earliestIdx = i
                    }
                } else {
                    earliestIdx = i
                }
            }

            if let bi = earliestIdx, scheduled[bi].alarm.dueMs <= nextHealthTime {
                let item = scheduled.remove(at: bi)
                if item.alarm.dueMs > healDeadline { break }
                if let v = doStep(.fired(epoch: item.epoch, item.alarm), at: max(nowMs, item.alarm.dueMs)) { return v }
                continue
            }

            if nextHealthTime > healDeadline { break }
            if let v = drainDueAlarms(upTo: nextHealthTime) { return v }
            lastHealthTick = nextHealthTime

            // Pick a ready applied link (newest / staged first, then active) that actually emitted a fresh state.
            var targetForHealth: (key: LinkKey, ack: UInt64)? = nil
            for key in appliedLinks.reversed() {
                if verifiedLinks.contains(key),
                   channelOpenLinks.contains(key),
                   let ackSeq = freshSentStateSeq(for: key, at: nextHealthTime)
                {
                    targetForHealth = (key, ackSeq)
                    break
                }
            }

            if let target = targetForHealth {
                let nextSeq = (highestHealthSeqSent[target.key] ?? 0) + 1
                let nextRx = (highestHealthRxSent[target.key] ?? 0) + 1
                let ev = Event.link(
                    epoch: target.key.epoch,
                    id: target.key.id,
                    .control(.health(seq: nextSeq, ack: target.ack, rx: nextRx, selected: true, output: true))
                )
                if let v = doStep(ev, at: nextHealthTime) { return v }
                if nextHealthTime > healStart {
                    postHealAdvancesByLink[target.key, default: 0] += 1
                }
            } else {
                nowMs = nextHealthTime
            }
        }

        if let v = drainDueAlarms(upTo: min(nowMs, healDeadline)) { return v }
        if isSenderHealed() {
            return nil
        }
        return "Liveness failure: Sender did not recover with fresh post-heal progress within 20s (wanted=\(machine.state.wanted), connected=\(machine.isConnected), sending=\(machine.isSending(at: nowMs)), seeking=\(machine.isSeeking), active=\(String(describing: machine.state.active?.phase)), staged=\(String(describing: machine.state.staged?.phase)))"
    }

    static func shrinkSenderSteps(_ original: [SenderStep], targetCategory: String? = nil) -> [SenderStep] {
        guard let initialErr = evaluateSenderSteps(original) else { return original }
        let wantCat = targetCategory ?? failureCategory(from: initialErr)
        func matches(_ candidate: [SenderStep]) -> Bool {
            guard let err = evaluateSenderSteps(candidate) else { return false }
            return failureCategory(from: err) == wantCat
        }

        var best = original
        var changed = true
        while changed && best.count > 1 {
            changed = false
            var chunk = max(1, best.count / 2)
            while chunk >= 1 {
                var i = 0
                while i + chunk <= best.count {
                    var candidate = best
                    candidate.removeSubrange(i..<(i + chunk))
                    if !candidate.isEmpty && matches(candidate) {
                        best = candidate
                        changed = true
                    } else {
                        i += chunk
                    }
                }
                if chunk == 1 { break }
                chunk /= 2
            }
        }
        return best
    }

    // MARK: - Receiver Generator, Evaluator & Shrinker

    static func generateReceiverSteps(seed: UInt64) -> [ReceiverStep] {
        var rng = SeededRNG(seed: seed)
        var steps: [ReceiverStep] = []

        // 90% start booted, listening, with rev1; 65% also warm up into active/receiving/verifying.
        if rng.nextInt(in: 0...9) < 9 {
            steps.append(ReceiverStep(deltaMs: 0, action: .credential(kind: 0)))
            steps.append(ReceiverStep(deltaMs: 0, action: .boot(port: Timing.defaultPort)))
            steps.append(ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)))
            if rng.nextInt(in: 0...9) < 6 {
                let stagePausedB = rng.nextInt(in: 0...3) == 0
                let warmup = stagePausedB ? 9 : Int(rng.nextInt(in: 4...10))
                for _ in 0..<warmup {
                    steps.append(ReceiverStep(deltaMs: 15, action: .advanceLifecycle))
                }
                // 25% of warmed-up runs stage a verified paused link B alongside active A
                // so dual-link interactions (path change, verification loss, A removal, races) are heavily explored!
                if stagePausedB {
                    steps.append(ReceiverStep(deltaMs: 15, action: .offer(peerKind: 0, revKind: 0, sessionKind: 0, boundaryValid: true, sdpValid: true)))
                    for _ in 0..<5 {
                        steps.append(ReceiverStep(deltaMs: 15, action: .advanceLifecycle))
                    }
                    let pauseKind = Int(rng.nextInt(in: 1...6))
                    steps.append(ReceiverStep(deltaMs: 15, action: .linkState(target: 1, staleEpoch: false, seqKind: 1, ackKind: 1, captureKind: pauseKind, muted: false)))
                }
            }
        }

        let count = Int(rng.nextInt(in: 20...50))
        for _ in 0..<count {
            let delta = rng.nextInt(in: 0...800)
            let roll = rng.nextInt(in: 0...99)
            let action: ReceiverAction
            switch roll {
            case 0...19:
                action = .advanceLifecycle
            case 20...28:
                let sub = rng.nextInt(in: 0...3)
                switch sub {
                case 0:
                    action = .offer(
                        peerKind: rng.nextInt(in: 0...9) < 8 ? 0 : 1,
                        revKind: rng.nextInt(in: 0...9) < 8 ? 0 : 1,
                        sessionKind: rng.nextInt(in: 0...9) < 7 ? 0 : Int(rng.nextInt(in: 1...2)),
                        boundaryValid: rng.nextInt(in: 0...9) > 0,
                        sdpValid: rng.nextInt(in: 0...9) > 0
                    )
                case 1:
                    let target = Int(rng.nextInt(in: 0...2))
                    action = .linkCreated(
                        target: target,
                        staleEpoch: rng.nextInt(in: 0...14) == 0,
                        success: rng.nextInt(in: 0...9) < 7,
                        failureIdx: Int(rng.nextInt(in: 0...UInt64(allFailures.count - 1)))
                    )
                case 2:
                    let target = Int(rng.nextInt(in: 0...2))
                    action = .linkAnswerReady(
                        target: target,
                        staleEpoch: rng.nextInt(in: 0...14) == 0,
                        staleTicket: rng.nextInt(in: 0...9) == 0,
                        revKind: rng.nextInt(in: 0...9) < 8 ? 0 : Int(rng.nextInt(in: 1...2)),
                        validSDP: rng.nextInt(in: 0...9) > 0,
                        success: rng.nextInt(in: 0...9) < 7,
                        failureIdx: Int(rng.nextInt(in: 0...UInt64(allFailures.count - 1)))
                    )
                default:
                    let target = Int(rng.nextInt(in: 0...2))
                    action = .replied(target: target, staleTicket: rng.nextInt(in: 0...9) == 0, success: rng.nextInt(in: 0...4) > 0)
                }
            case 29...41:
                let target = Int(rng.nextInt(in: 0...2))
                let bRoll = rng.nextInt(in: 0...19)
                let boundaryKind = bRoll < 8 ? 1 : (bRoll < 18 ? 0 : 2)
                action = .linkTransport(
                    target: target,
                    staleEpoch: rng.nextInt(in: 0...14) == 0,
                    ice: rng.nextInt(in: 0...4) > 0,
                    dtls: rng.nextInt(in: 0...4) > 0,
                    boundaryKind: boundaryKind
                )
            case 42...46:
                action = .linkChannelOpen(target: Int(rng.nextInt(in: 0...2)), staleEpoch: rng.nextInt(in: 0...14) == 0)
            case 47...62:
                let target = Int(rng.nextInt(in: 0...2))
                let capRoll = rng.nextInt(in: 0...19)
                let capKind: Int
                if capRoll < 7 { capKind = 0 } // running
                else if capRoll < 17 { capKind = Int(rng.nextInt(in: 1...6)) } // known pauses incl. recovering
                else { capKind = Int(rng.nextInt(in: 7...11)) } // terminal or bogus
                let seqKind = rng.nextInt(in: 0...9) < 8 ? 1 : (rng.nextInt(in: 0...1) == 0 ? 0 : 2)
                let ackRoll = rng.nextInt(in: 0...9)
                let ackKind = ackRoll < 7 ? 1 : (ackRoll < 9 ? 0 : 2)
                action = .linkState(
                    target: target,
                    staleEpoch: rng.nextInt(in: 0...14) == 0,
                    seqKind: seqKind,
                    ackKind: ackKind,
                    captureKind: capKind,
                    muted: rng.nextInt(in: 0...3) == 0
                )
            case 63...71:
                let target = Int(rng.nextInt(in: 0...2))
                let rxRoll = rng.nextInt(in: 0...9)
                let rxKind = rxRoll < 7 ? 1 : (rxRoll < 9 ? 0 : 2)
                action = .linkPackets(target: target, staleEpoch: rng.nextInt(in: 0...14) == 0, rxKind: rxKind)
            case 72...85:
                if rng.nextInt(in: 0...4) == 0 {
                    action = .fireStaleAlarm(index: Int(rng.nextInt(in: 0...7)), wrongEpoch: rng.nextInt(in: 0...2) == 0)
                } else {
                    let tRoll = rng.nextInt(in: 0...9)
                    let timingKind = tRoll < 6 ? 0 : (tRoll < 8 ? 1 : 2)
                    action = .fireScheduled(index: Int(rng.nextInt(in: 0...7)), timingKind: timingKind)
                }
            case 86...89:
                action = .pathChanged
            case 90...91:
                let sub = rng.nextInt(in: 0...5)
                if sub == 0 {
                    action = .deviceReturned
                } else if sub == 1 {
                    action = .blackHolePresent(rng.nextInt(in: 0...1) == 0)
                } else if sub == 2 {
                    action = .requestMute(rng.nextInt(in: 0...1) == 0)
                } else {
                    action = .output(staleToken: rng.nextInt(in: 0...9) == 0, stateKind: Int(rng.nextInt(in: 0...4)))
                }
            case 92...93:
                if rng.nextInt(in: 0...3) == 0 {
                    action = .listenerFailed(staleToken: rng.nextInt(in: 0...4) == 0)
                } else {
                    action = .listenerResult(
                        staleToken: rng.nextInt(in: 0...9) == 0,
                        stateKind: Int(rng.nextInt(in: 0...4)),
                        invalidKind: Int(rng.nextInt(in: 0...3))
                    )
                }
            case 94...96:
                let target = Int(rng.nextInt(in: 0...2))
                let sub = rng.nextInt(in: 0...7)
                switch sub {
                case 0, 1: action = .linkClosed(target: target, staleEpoch: rng.nextInt(in: 0...14) == 0, failureIdx: Int(rng.nextInt(in: 0...UInt64(allFailures.count - 1))))
                case 2, 3: action = .linkBye(target: target, staleEpoch: false, seqKind: 1)
                case 4: action = .linkPing(target: target, staleEpoch: false, seqKind: 1)
                case 5: action = .linkWrongControl(target: target, staleEpoch: false, kind: Int(rng.nextInt(in: 0...2)))
                case 6: action = .cancelled(staleTicket: rng.nextInt(in: 0...3) == 0)
                default: action = .linkSenderOnly(target: target, staleEpoch: rng.nextInt(in: 0...14) == 0, kind: Int(rng.nextInt(in: 0...3)))
                }
            case 97:
                let sub = rng.nextInt(in: 0...6)
                switch sub {
                case 0: action = .credential(kind: Int(rng.nextInt(in: 0...2)))
                case 1: action = .sleep
                case 2: action = .wake
                case 3: action = .pairing(rng.nextInt(in: 0...1) == 0)
                case 4: action = .storeFailed
                case 5: action = .boot(port: Timing.defaultPort)
                default: action = rng.nextInt(in: 0...3) == 0 ? .shutdown : .wake
                }
            default:
                // 2% dedicated to all 9 sender-only top-level Event cases so every case has strong coverage.
                action = .senderOnlyEvent(kind: Int(rng.nextInt(in: 0...8)))
            }
            steps.append(ReceiverStep(deltaMs: delta, action: action))
        }
        return steps
    }

    static func evaluateReceiverSteps(_ steps: [ReceiverStep]) -> String? {
        evaluateReceiverSteps(steps, makeMachine: { ReceiverMachine() })
    }

    static func evaluateReceiverSteps<R: InspectableReceiver>(
        _ steps: [ReceiverStep],
        makeMachine: () -> R,
        checkInvariants: Bool = true,
        onEvent: (Event) -> Void = { _ in },
        onRecoveryEvent: (UInt64, Event) -> Void = { _, _ in }
    ) -> String? {
        var machine = makeMachine()
        var checker = ReceiverInvariantChecker()
        var nowMs: UInt64 = 1_000
        let uuids = DeterministicUUIDs()
        var scheduled: [(epoch: UInt64, alarm: Alarm)] = []
        var staleAlarms: [(epoch: UInt64, alarm: Alarm)] = []
        var closedLinkIDs: [UUID] = []

        // Independent outstanding-effects & readiness ledger for Phase 2 (answers emitted effects ONLY).
        // All link readiness, capture, and control state is keyed by (epoch, linkID), and stale callbacks are rejected.
        var currentEpoch: UInt64 = 0
        var isAsleep = false
        var isShutDown = false
        var shutdownSent = false
        var currentCredential: UUID? = nil
        var currentListenerToken: UInt64 = 0
        var outstandingListen: (token: UInt64, port: UInt16)? = nil
        var isListeningOnExpectedBoundary = false
        var currentOutputToken: UInt64 = 0
        var outstandingOutputOpen: UInt64? = nil
        var isOutputRunning = false
        var admittedLinks: Set<LinkKey> = []
        var outstandingCreate: [LinkKey] = []
        var outstandingAnswer: [(key: LinkKey, ticket: UUID, revision: UUID)] = []
        var outstandingAnswerReply: [(key: LinkKey, ticket: UUID)] = []
        var committedLinks: [LinkKey] = []
        var verifiedLinks: Set<LinkKey> = []
        var channelOpenLinks: Set<LinkKey> = []
        var linkCapture: [LinkKey: String] = [:]
        var emittedHealthSeq: [LinkKey: UInt64] = [:]
        var highestEmittedSeq: [LinkKey: UInt64] = [:]
        var highestStateSeqSent: [LinkKey: UInt64] = [:]
        var highestRxSent: [LinkKey: UInt64] = [:]
        var lastRecoveryRunningSnapshotAtMs: [LinkKey: UInt64] = [:]

        func clearLinkTracking(_ key: LinkKey) {
            admittedLinks.remove(key)
            outstandingCreate.removeAll { $0 == key }
            outstandingAnswer.removeAll { $0.key == key }
            outstandingAnswerReply.removeAll { $0.key == key }
            committedLinks.removeAll { $0 == key }
            verifiedLinks.remove(key)
            channelOpenLinks.remove(key)
            linkCapture.removeValue(forKey: key)
            emittedHealthSeq.removeValue(forKey: key)
            highestEmittedSeq.removeValue(forKey: key)
            highestStateSeqSent.removeValue(forKey: key)
            highestRxSent.removeValue(forKey: key)
            lastRecoveryRunningSnapshotAtMs.removeValue(forKey: key)
        }

        func applyEffects(_ effects: [Effect]) {
            for eff in effects {
                switch eff {
                case let .listen(tok, port):
                    currentListenerToken = tok
                    if let port {
                        outstandingListen = (tok, port)
                    } else {
                        outstandingListen = nil
                        isListeningOnExpectedBoundary = false
                    }
                case let .output(tok, run):
                    currentOutputToken = tok
                    if run {
                        outstandingOutputOpen = tok
                        isOutputRunning = false
                    } else {
                        outstandingOutputOpen = nil
                        isOutputRunning = false
                    }
                case let .arm(ep, alarm):
                    scheduled.append((ep, alarm))
                case let .cancel(ep, alarm):
                    scheduled.removeAll { $0.epoch == ep && $0.alarm == alarm }
                    if staleAlarms.count < 16 { staleAlarms.append((ep, alarm)) }
                case let .reply(id, ticket, reply):
                    if case .answer = reply {
                        let key = LinkKey(epoch: currentEpoch, id: id)
                        if admittedLinks.contains(key) {
                            if !committedLinks.contains(key) {
                                committedLinks.append(key)
                            }
                            outstandingAnswerReply.append((key, ticket))
                        }
                    }
                case let .link(ep, id, linkEff):
                    let key = LinkKey(epoch: ep, id: id)
                    switch linkEff {
                    case .create:
                        admittedLinks.insert(key)
                        outstandingCreate.append(key)
                    case let .answer(ticket, rev, _):
                        outstandingAnswer.append((key, ticket, rev))
                    case let .send(.health(seq, _, _, _, _)):
                        emittedHealthSeq[key] = seq
                        highestEmittedSeq[key] = max(highestEmittedSeq[key] ?? 0, seq)
                    case let .send(.muteRequest(seq, _, _, _)):
                        highestEmittedSeq[key] = max(highestEmittedSeq[key] ?? 0, seq)
                    case let .send(.pong(seq, _)):
                        highestEmittedSeq[key] = max(highestEmittedSeq[key] ?? 0, seq)
                    case .close:
                        if closedLinkIDs.count < 16 { closedLinkIDs.append(id) }
                        clearLinkTracking(key)
                    default:
                        break
                    }
                default:
                    break
                }
            }
        }

        func recordEventForOutstanding(_ event: Event) {
            guard !isShutDown else { return }
            switch event {
            case .shutdown:
                isShutDown = true
                outstandingListen = nil
                isListeningOnExpectedBoundary = false
                outstandingOutputOpen = nil
                isOutputRunning = false
                admittedLinks.removeAll()
                outstandingCreate.removeAll()
                outstandingAnswer.removeAll()
                outstandingAnswerReply.removeAll()
                committedLinks.removeAll()
                verifiedLinks.removeAll()
                channelOpenLinks.removeAll()
                linkCapture.removeAll()
                emittedHealthSeq.removeAll()
                highestEmittedSeq.removeAll()
                highestStateSeqSent.removeAll()
                highestRxSent.removeAll()
                lastRecoveryRunningSnapshotAtMs.removeAll()
            case .sleep:
                guard !isAsleep else { return }
                isAsleep = true
                outstandingListen = nil
                isListeningOnExpectedBoundary = false
                outstandingOutputOpen = nil
                isOutputRunning = false
                admittedLinks.removeAll()
                outstandingCreate.removeAll()
                outstandingAnswer.removeAll()
                outstandingAnswerReply.removeAll()
                committedLinks.removeAll()
                verifiedLinks.removeAll()
                channelOpenLinks.removeAll()
                linkCapture.removeAll()
                emittedHealthSeq.removeAll()
                highestEmittedSeq.removeAll()
                highestStateSeqSent.removeAll()
                highestRxSent.removeAll()
                lastRecoveryRunningSnapshotAtMs.removeAll()
            case .wake:
                isAsleep = false
            case let .credential(active: newRev):
                currentCredential = newRev
            case .pathChanged:
                guard !isAsleep else { return }
                verifiedLinks.removeAll()
            case let .listener(tok, state, _):
                guard !isAsleep, tok == currentListenerToken else { return }
                if outstandingListen?.token == tok {
                    outstandingListen = nil
                }
                if case .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: _) = state {
                    isListeningOnExpectedBoundary = true
                } else {
                    isListeningOnExpectedBoundary = false
                }
            case let .output(tok, outState):
                guard !isAsleep, tok == currentOutputToken else { return }
                switch outState {
                case .starting:
                    outstandingOutputOpen = tok
                    isOutputRunning = false
                case .running:
                    outstandingOutputOpen = nil
                    isOutputRunning = true
                case .deviceMissing, .failed, .stopped:
                    outstandingOutputOpen = nil
                    isOutputRunning = false
                }
            case let .replied(id, ticket, _):
                guard !isAsleep else { return }
                outstandingAnswerReply.removeAll { $0.key.epoch == currentEpoch && $0.key.id == id && $0.ticket == ticket }
            case let .link(ep, id, linkEv):
                // Reject stale-epoch or asleep link callbacks completely so readiness & capture state are never polluted!
                guard !isAsleep, ep == currentEpoch else { return }
                let key = LinkKey(epoch: ep, id: id)
                switch linkEv {
                case .created:
                    outstandingCreate.removeAll { $0 == key }
                case let .answerReady(ticket, _, _):
                    outstandingAnswer.removeAll { $0.key == key && $0.ticket == ticket }
                case let .transport(ice, dtls, sel):
                    guard admittedLinks.contains(key) else { return }
                    if ice && dtls && sel == TestFixtures.receiverBoundary {
                        verifiedLinks.insert(key)
                    } else {
                        verifiedLinks.remove(key)
                    }
                case .channelOpen:
                    guard admittedLinks.contains(key) else { return }
                    channelOpenLinks.insert(key)
                case let .control(ctrl):
                    // Receiver ignores control messages until the link is committed and its control channel is open.
                    guard committedLinks.contains(key), channelOpenLinks.contains(key) else { return }
                    switch ctrl {
                    case let .state(seq, ack, cap, _, _):
                        guard seq > 0, seq > (highestStateSeqSent[key] ?? 0) else { return }
                        guard ack <= (highestEmittedSeq[key] ?? 0) else { return }
                        guard LedgerCaptureTable.isWireValidNonTerminal(cap) else { return }
                        highestStateSeqSent[key] = seq
                        linkCapture[key] = cap
                    case let .bye(seq, _):
                        guard seq > 0, seq > (highestStateSeqSent[key] ?? 0) else { return }
                        highestStateSeqSent[key] = seq
                    case let .ping(seq, _):
                        guard seq > 0, seq > (highestStateSeqSent[key] ?? 0) else { return }
                        highestStateSeqSent[key] = seq
                    case .health, .pong, .muteRequest:
                        break
                    }
                case let .packets(rx):
                    guard committedLinks.contains(key) else { return }
                    if rx > (highestRxSent[key] ?? 0) { highestRxSent[key] = rx }
                default:
                    break
                }
            default:
                break
            }
        }

        func doStep(_ event: Event, at t: UInt64, recordCoverage: Bool = false, isRecovery: Bool = false) -> String? {
            nowMs = max(nowMs, t)
            if recordCoverage {
                onEvent(event)
            }
            if isRecovery {
                onRecoveryEvent(nowMs, event)
            }
            let wasAsleep = isAsleep
            let wasShutDown = isShutDown
            recordEventForOutstanding(event)
            let effects = machine.step(event, nowMs: nowMs, newID: uuids.next)
            applyEffects(effects)
            if case .shutdown = event, !wasShutDown {
                currentEpoch &+= 1
            } else if case .sleep = event, !wasAsleep, !wasShutDown {
                currentEpoch &+= 1
            }
            if checkInvariants {
                if let v = checker.check(event: event, nowMs: nowMs, after: machine, effects: effects) {
                    return "t=\(nowMs)ms \(v) [event=\(event)]"
                }
            }
            return nil
        }

        func earliestDueAlarmIndex(upTo limitMs: UInt64) -> Int? {
            var best: Int?
            for (i, item) in scheduled.enumerated() where item.alarm.dueMs <= limitMs {
                if let bi = best {
                    let b = scheduled[bi].alarm
                    if item.alarm.dueMs < b.dueMs || (item.alarm.dueMs == b.dueMs && item.alarm.token < b.token) {
                        best = i
                    }
                } else {
                    best = i
                }
            }
            return best
        }

        func drainDueAlarms(upTo limitMs: UInt64, isRecovery: Bool = false) -> String? {
            while let di = earliestDueAlarmIndex(upTo: limitMs) {
                let item = scheduled.remove(at: di)
                if let v = doStep(.fired(epoch: item.epoch, item.alarm), at: max(nowMs, item.alarm.dueMs), isRecovery: isRecovery) {
                    return v
                }
            }
            return nil
        }

        func resolveTarget(_ target: Int) -> (id: UUID, slot: Slot?) {
            switch target {
            case 0:
                if let a = machine.state.active { return (a.id, a) }
                if let b = machine.state.staged { return (b.id, b) }
            case 1:
                if let b = machine.state.staged { return (b.id, b) }
                if let a = machine.state.active { return (a.id, a) }
            default:
                if let old = closedLinkIDs.last { return (old, nil) }
            }
            return (uuids.next(), nil)
        }

        for step in steps {
            let targetTime = nowMs + step.deltaMs
            var overrideTime = targetTime
            let event: Event

            switch step.action {
            case .advanceLifecycle:
                guard !machine.state.asleep else { continue }
                let ep = machine.state.epoch
                if let outTok = outstandingOutputOpen {
                    event = .output(token: outTok, .running)
                } else if let req = outstandingListen, !isListeningOnExpectedBoundary {
                    event = .listener(
                        token: req.token,
                        .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: req.port),
                        invalidLinks: []
                    )
                } else if let op = outstandingCreate.first {
                    event = .link(epoch: op.epoch, id: op.id, .created(.success(())))
                } else if let op = outstandingAnswer.first {
                    event = .link(epoch: op.key.epoch, id: op.key.id, .answerReady(ticket: op.ticket, revision: currentCredential, .success(TestFixtures.answerSDP)))
                } else if let rep = outstandingAnswerReply.first {
                    event = .replied(id: rep.key.id, ticket: rep.ticket, .success(()))
                } else if let staged = machine.state.staged, committedLinks.contains(LinkKey(epoch: ep, id: staged.id)) {
                    let key = LinkKey(epoch: ep, id: staged.id)
                    if !verifiedLinks.contains(key) {
                        event = .link(epoch: ep, id: staged.id, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary))
                    } else if !channelOpenLinks.contains(key) {
                        event = .link(epoch: ep, id: staged.id, .channelOpen)
                    } else if !LedgerCaptureTable.isWireRunning(linkCapture[key]) {
                        let nextSeq = max(highestStateSeqSent[key] ?? 0, staged.seen) + 1
                        event = .link(epoch: ep, id: staged.id, .control(.state(seq: nextSeq, ack: emittedHealthSeq[key] ?? 0, capture: "running", muted: false, muteRev: staged.muteRevision)))
                    } else {
                        let nextRx = max(highestRxSent[key] ?? 0, staged.rx) + 1
                        event = .link(epoch: ep, id: staged.id, .packets(nextRx))
                    }
                } else if let active = machine.state.active, committedLinks.contains(LinkKey(epoch: ep, id: active.id)) {
                    let key = LinkKey(epoch: ep, id: active.id)
                    if !verifiedLinks.contains(key) {
                        event = .link(epoch: ep, id: active.id, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary))
                    } else if LedgerCaptureTable.isWireRunning(linkCapture[key]) {
                        let nextRx = max(highestRxSent[key] ?? 0, active.rx) + 1
                        event = .link(epoch: ep, id: active.id, .packets(nextRx))
                    } else {
                        let nextSeq = max(highestStateSeqSent[key] ?? 0, active.seen) + 1
                        event = .link(epoch: ep, id: active.id, .control(.state(seq: nextSeq, ack: emittedHealthSeq[key] ?? 0, capture: "running", muted: false, muteRev: active.muteRevision)))
                    }
                } else if let rev = currentCredential, isListeningOnExpectedBoundary {
                    event = .offer(id: uuids.next(), ticket: uuids.next(), peer: TestFixtures.peerID, revision: rev, session: uuids.next(), boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP)
                } else {
                    continue
                }
            case let .boot(port):
                event = .boot(port)
            case .sleep:
                event = .sleep
            case .wake:
                event = .wake
            case .shutdown:
                shutdownSent = true
                event = .shutdown
            case .pathChanged:
                event = .pathChanged
            case let .pairing(p):
                event = .pairing(p)
            case let .listenerFailed(staleToken):
                let tok = staleToken && machine.state.listenerToken > 0 ? machine.state.listenerToken - 1 : machine.state.listenerToken
                event = .listenerFailed(tok)
            case let .listenerResult(staleToken, stateKind, invalidKind):
                let tok = staleToken && machine.state.listenerToken > 0 ? machine.state.listenerToken - 1 : machine.state.listenerToken
                let lState: ListenerState
                switch stateKind {
                case 0: lState = .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: Timing.defaultPort)
                case 1: lState = .listening(address: "100.64.99.99", index: 42, port: Timing.defaultPort)
                case 2: lState = .unavailable("down")
                case 3: lState = .portInUse(Timing.defaultPort)
                default: lState = .stopped
                }
                var invalid: Set<UUID> = []
                if invalidKind == 1, let a = machine.state.active { invalid.insert(a.id) }
                if invalidKind == 2, let b = machine.state.staged { invalid.insert(b.id) }
                if invalidKind == 3 {
                    if let a = machine.state.active { invalid.insert(a.id) }
                    if let b = machine.state.staged { invalid.insert(b.id) }
                }
                event = .listener(token: tok, lState, invalidLinks: invalid)
            case let .credential(kind):
                let rev: UUID? = (kind == 0) ? TestFixtures.revision1 : (kind == 1 ? TestFixtures.revision2 : nil)
                event = .credential(active: rev)
            case .storeFailed:
                event = .storeFailed("disk full")
            case let .offer(peerKind, revKind, sessionKind, boundaryValid, sdpValid):
                let peer = (peerKind == 0) ? TestFixtures.peerID : TestFixtures.otherPeerID
                let rev = (revKind == 0) ? (machine.state.revision ?? TestFixtures.revision1) : TestFixtures.revision2
                let session: UUID
                if sessionKind == 1, let s = machine.state.active?.session { session = s }
                else if sessionKind == 2, let s = machine.state.staged?.session { session = s }
                else { session = uuids.next() }
                let boundary = boundaryValid ? TestFixtures.receiverBoundary : LinkBoundary(local: "100.64.0.99", remote: "100.64.0.1", index: 9)
                let sdp = sdpValid ? TestFixtures.offerSDP : Data()
                event = .offer(id: uuids.next(), ticket: uuids.next(), peer: peer, revision: rev, session: session, boundary: boundary, sdp: sdp)
            case let .cancelled(staleTicket):
                let id = machine.state.staged?.id ?? uuids.next()
                let ticket = staleTicket ? uuids.next() : (machine.state.staged?.ticket ?? uuids.next())
                event = .cancelled(id: id, ticket: ticket)
            case let .replied(target, staleTicket, success):
                let (id, slot) = resolveTarget(target)
                let ticket = staleTicket ? uuids.next() : (slot?.ticket ?? uuids.next())
                event = .replied(id: id, ticket: ticket, success ? .success(()) : .failure(.timeout))
            case let .output(staleToken, stateKind):
                let tok = staleToken && machine.state.outputToken > 0 ? machine.state.outputToken - 1 : machine.state.outputToken
                let outState: OutputState
                switch stateKind {
                case 0: outState = .running
                case 1: outState = .starting
                case 2: outState = .deviceMissing
                case 3: outState = .failed("err")
                default: outState = .stopped
                }
                event = .output(token: tok, outState)
            case .deviceReturned:
                event = .deviceReturned
            case let .blackHolePresent(present):
                event = .blackHolePresent(present)
            case let .requestMute(desired):
                event = .requestMute(desired)
            case let .linkCreated(target, staleEpoch, success, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let res: Result<Void, SignalFailure> = success ? .success(()) : .failure(allFailures[failureIdx % allFailures.count])
                event = .link(epoch: ep, id: id, .created(res))
            case let .linkAnswerReady(target, staleEpoch, staleTicket, revKind, validSDP, success, failureIdx):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let ticket = staleTicket ? uuids.next() : (slot?.ticket ?? uuids.next())
                let rev: UUID? = (revKind == 0) ? machine.state.revision : (revKind == 1 ? TestFixtures.revision2 : nil)
                let res: Result<Data, SignalFailure> = success ? .success(validSDP ? TestFixtures.answerSDP : Data()) : .failure(allFailures[failureIdx % allFailures.count])
                event = .link(epoch: ep, id: id, .answerReady(ticket: ticket, revision: rev, res))
            case let .linkTransport(target, staleEpoch, ice, dtls, boundaryKind):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let sel: LinkBoundary?
                switch boundaryKind {
                case 1: sel = TestFixtures.receiverBoundary
                case 2: sel = LinkBoundary(local: "192.168.1.9", remote: "100.64.0.1", index: 9)
                default: sel = nil
                }
                event = .link(epoch: ep, id: id, .transport(iceConnected: ice, dtlsConnected: dtls, selected: sel))
            case let .linkChannelOpen(target, staleEpoch):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .link(epoch: ep, id: id, .channelOpen)
            case let .linkState(target, staleEpoch, seqKind, ackKind, captureKind, muted):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let curSeen = slot?.seen ?? 0
                let seq: UInt64 = (seqKind == 1) ? (curSeen + 1) : (seqKind == 0 ? curSeen : 0)
                let curSent = slot?.sent ?? 0
                let ack: UInt64 = (ackKind == 1) ? curSent : (ackKind == 0 ? 0 : curSent + 5)
                let cap = allReceiverWireCaptures[captureKind % allReceiverWireCaptures.count]
                let baseRev = slot?.muteRevision ?? 0
                let nextRev = (muted != (slot?.muted ?? false)) ? (baseRev &+ 1) : baseRev
                event = .link(epoch: ep, id: id, .control(.state(seq: seq, ack: ack, capture: cap, muted: muted, muteRev: nextRev)))
            case let .linkBye(target, staleEpoch, seqKind):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let seq: UInt64 = (seqKind == 1) ? ((slot?.seen ?? 0) + 1) : 0
                event = .link(epoch: ep, id: id, .control(.bye(seq: seq, reason: "stop")))
            case let .linkPing(target, staleEpoch, seqKind):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let seq: UInt64 = (seqKind == 1) ? ((slot?.seen ?? 0) + 1) : 0
                event = .link(epoch: ep, id: id, .control(.ping(seq: seq, ns: 42)))
            case let .linkWrongControl(target, staleEpoch, kind):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let seq = (slot?.seen ?? 0) + 1
                switch kind % 3 {
                case 0:
                    event = .link(epoch: ep, id: id, .control(.pong(seq: seq, ns: 42)))
                case 1:
                    event = .link(epoch: ep, id: id, .control(.muteRequest(seq: seq, id: 1, muted: true, muteRev: 0)))
                default:
                    event = .link(epoch: ep, id: id, .control(.health(seq: seq, ack: 0, rx: 1, selected: true, output: true)))
                }
            case let .linkSenderOnly(target, staleEpoch, kind):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                switch kind % 4 {
                case 0: event = .link(epoch: ep, id: id, .opened(.success(TestFixtures.boundary)))
                case 1: event = .link(epoch: ep, id: id, .prepared(.success(TestFixtures.offerSDP)))
                case 2: event = .link(epoch: ep, id: id, .negotiated(.success(TestFixtures.answerSDP)))
                default: event = .link(epoch: ep, id: id, .applied(.success(())))
                }
            case let .linkPackets(target, staleEpoch, rxKind):
                let (id, slot) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                let curRx = slot?.rx ?? 0
                let rx: UInt64 = (rxKind == 1) ? (curRx + 1) : (rxKind == 0 ? curRx : (curRx > 0 ? curRx - 1 : 0))
                event = .link(epoch: ep, id: id, .packets(rx))
            case let .linkClosed(target, staleEpoch, failureIdx):
                let (id, _) = resolveTarget(target)
                let ep = staleEpoch && machine.state.epoch > 0 ? machine.state.epoch - 1 : machine.state.epoch
                event = .link(epoch: ep, id: id, .closed(allFailures[failureIdx % allFailures.count]))
            case let .fireScheduled(index, timingKind):
                guard !scheduled.isEmpty else { continue }
                let idx = index % scheduled.count
                let item = scheduled.remove(at: idx)
                if staleAlarms.count < 16 { staleAlarms.append(item) }
                switch timingKind {
                case 0: overrideTime = max(nowMs, item.alarm.dueMs)
                case 1: overrideTime = item.alarm.dueMs > nowMs + 10 ? (nowMs + (item.alarm.dueMs - nowMs) / 2) : max(nowMs, item.alarm.dueMs)
                default: overrideTime = max(nowMs, item.alarm.dueMs) + 150
                }
                event = .fired(epoch: item.epoch, item.alarm)
            case let .fireStaleAlarm(index, wrongEpoch):
                guard !staleAlarms.isEmpty else { continue }
                let item = staleAlarms[index % staleAlarms.count]
                let ep = wrongEpoch ? item.epoch &+ 7 : item.epoch
                event = .fired(epoch: ep, item.alarm)
            case let .senderOnlyEvent(kind):
                switch kind % 9 {
                case 0: event = .start(TestFixtures.peerID, revision: TestFixtures.revision1)
                case 1: event = .stop
                case 2: event = .mute(true)
                case 3: event = .publishStateSnapshot(epoch: machine.state.epoch, linkID: uuids.next())
                case 4: event = .settings(CaptureSettings(voiceProcessing: .on, bluetoothMic: true))
                case 5: event = .foreground(false)
                case 6: event = .permission(machine.state.epoch, granted: true)
                case 7: event = .capture(machine.state.epoch, .running)
                default: event = .startFailed(machine.state.epoch, CaptureFailure(category: .audioUnitFailed))
                }
            }

            if let v = doStep(event, at: overrideTime, recordCoverage: true) {
                return v
            }
        }

        // Phase 2: Strict healthy phase — answers OUTSTANDING EFFECTS ONLY, never invents progress,
        // keys readiness by (epoch, linkID), rejects stale callbacks, repeats fresh running snapshots
        // during recovery like the real sender (every Timing.senderSnapshotIntervalMs = 1000 ms),
        // drains ALL due alarms before judging success, and requires fresh post-heal routed audio!
        if shutdownSent {
            guard machine.state.isShutdown else {
                return "Shutdown failure: Receiver did not enter terminal isShutdown state"
            }
            for probe in [Event.shutdown, .wake, .boot(Timing.defaultPort), .blackHolePresent(false)] {
                if let v = doStep(probe, at: nowMs + 10) { return v }
            }
            return nil
        }
        if machine.state.isShutdown {
            return "Shutdown failure: Receiver entered isShutdown without .shutdown event"
        }
        if let v = drainDueAlarms(upTo: nowMs) { return v }
        let healStart = nowMs
        let healDeadline = healStart + 20_000
        var postHealRoutedPacketsByLink: [LinkKey: Int] = [:]
        lastRecoveryRunningSnapshotAtMs.removeAll()

        func isReceiverHealed() -> Bool {
            guard let rID = machine.routedLinkID,
                  (!checkInvariants || checker.trackedRoute == rID),
                  machine.state.active?.id == rID,
                  machine.state.active?.phase == .receiving,
                  machine.state.output == .running,
                  isOutputRunning,
                  (postHealRoutedPacketsByLink[LinkKey(epoch: currentEpoch, id: rID)] ?? 0) >= 2
            else { return false }
            return true
        }

        if isAsleep {
            let t = nowMs + 10
            if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
            if let v = doStep(.wake, at: t, isRecovery: true) { return v }
        }
        if currentCredential == nil {
            let t = nowMs + 10
            if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
            if let v = doStep(.credential(active: TestFixtures.revision1), at: t, isRecovery: true) { return v }
        }
        if !isListeningOnExpectedBoundary && outstandingListen == nil {
            // Request listener reconcile via .boot; ONLY proceeds if machine actually emits `.listen`!
            let t = nowMs + 10
            if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
            if let v = doStep(.boot(Timing.defaultPort), at: t, isRecovery: true) { return v }
        }

        var lastOfferAttemptMs: UInt64 = 0
        var lastDeviceReturnMs: UInt64 = 0
        var stepBudget = 0

        while nowMs <= healDeadline && stepBudget < 2_000 {
            stepBudget += 1
            // ALWAYS drain due alarms BEFORE judging success or sending callbacks.
            if let v = drainDueAlarms(upTo: nowMs, isRecovery: true) { return v }
            if isReceiverHealed() {
                return nil
            }

            // 1. Answer outstanding `.listen` effect ONLY!
            if let req = outstandingListen {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                if outstandingListen?.token == req.token {
                    if let v = doStep(
                        .listener(
                            token: req.token,
                            .listening(
                                address: TestFixtures.receiverBoundary.localAddress,
                                index: TestFixtures.receiverBoundary.localInterfaceIndex,
                                port: req.port
                            ),
                            invalidLinks: []
                        ),
                        at: t,
                        isRecovery: true
                    ) { return v }
                }
                continue
            }

            // 2. Answer outstanding `.output(run: true)` effect ONLY!
            if let outTok = outstandingOutputOpen {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                if outstandingOutputOpen == outTok {
                    if let v = doStep(.output(token: outTok, .running), at: t, isRecovery: true) { return v }
                }
                continue
            }

            // If committed links exist and output is not running (e.g. .deviceMissing / .failed from Phase 1),
            // notify .deviceReturned once to let Receiver emit `.output(run: true)` — never fabricate `.output(.running)`.
            if !committedLinks.isEmpty && !isOutputRunning && outstandingOutputOpen == nil && nowMs >= lastDeviceReturnMs + 200 {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                lastDeviceReturnMs = t
                if let v = doStep(.deviceReturned, at: t, isRecovery: true) { return v }
                continue
            }

            // 3. Answer outstanding `.create`, `.answer`, `.reply(.answer)` effects ONLY!
            if let op = outstandingCreate.first {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                if outstandingCreate.contains(op) {
                    if let v = doStep(.link(epoch: op.epoch, id: op.id, .created(.success(()))), at: t, isRecovery: true) { return v }
                }
                continue
            }
            if let op = outstandingAnswer.first {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                if outstandingAnswer.contains(where: { $0.key == op.key && $0.ticket == op.ticket }) {
                    if let v = doStep(.link(epoch: op.key.epoch, id: op.key.id, .answerReady(ticket: op.ticket, revision: currentCredential, .success(TestFixtures.answerSDP))), at: t, isRecovery: true) { return v }
                }
                continue
            }
            if let rep = outstandingAnswerReply.first {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                if outstandingAnswerReply.contains(where: { $0.key == rep.key && $0.ticket == rep.ticket }) {
                    if let v = doStep(.replied(id: rep.key.id, ticket: rep.ticket, .success(())), at: t, isRecovery: true) { return v }
                }
                continue
            }

            // 4. Drive an existing committed link (newest committed link first: staged B if present, else active A).
            if let key = committedLinks.last {
                if !verifiedLinks.contains(key) {
                    let t = nowMs + 10
                    if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                    if committedLinks.contains(key) && !verifiedLinks.contains(key) {
                        if let v = doStep(.link(epoch: key.epoch, id: key.id, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary)), at: t, isRecovery: true) { return v }
                    }
                    continue
                }
                if !channelOpenLinks.contains(key) {
                    let t = nowMs + 10
                    if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                    if committedLinks.contains(key) && !channelOpenLinks.contains(key) {
                        if let v = doStep(.link(epoch: key.epoch, id: key.id, .channelOpen), at: t, isRecovery: true) { return v }
                    }
                    continue
                }

                // Deliver a fresh "running" snapshot immediately on entering recovery and repeat every
                // Timing.senderSnapshotIntervalMs (1,000 ms) while recovering — matching the real sender!
                let needsFreshRunningSnapshot: Bool
                if !LedgerCaptureTable.isWireRunning(linkCapture[key]) {
                    needsFreshRunningSnapshot = true
                } else if let lastSnapAt = lastRecoveryRunningSnapshotAtMs[key] {
                    needsFreshRunningSnapshot = nowMs >= lastSnapAt + Timing.senderSnapshotIntervalMs
                } else {
                    needsFreshRunningSnapshot = true
                }
                if needsFreshRunningSnapshot {
                    let t = nowMs + 10
                    if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                    if committedLinks.contains(key) && channelOpenLinks.contains(key) {
                        let nextSeq = (highestStateSeqSent[key] ?? 0) + 1
                        let ackSeq = emittedHealthSeq[key] ?? 0
                        if let v = doStep(.link(epoch: key.epoch, id: key.id, .control(.state(seq: nextSeq, ack: ackSeq, capture: "running", muted: false, muteRev: 0))), at: t, isRecovery: true) { return v }
                        if committedLinks.contains(key) {
                            lastRecoveryRunningSnapshotAtMs[key] = t
                        }
                    }
                    continue
                }

                let t = nowMs + 20
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                if committedLinks.contains(key) {
                    let nextRx = (highestRxSent[key] ?? 0) + 1
                    if let v = doStep(.link(epoch: key.epoch, id: key.id, .packets(nextRx)), at: t, isRecovery: true) { return v }
                    if t > healStart && machine.routedLinkID == key.id && currentEpoch == key.epoch && isOutputRunning {
                        postHealRoutedPacketsByLink[key, default: 0] += 1
                    }
                }
                continue
            }

            // 5. No committed link ready — if listening on expected boundary and no staged offer in flight, send a fresh offer.
            let hasStaged = admittedLinks.count > committedLinks.count
            if isListeningOnExpectedBoundary,
               let rev = currentCredential,
               outstandingCreate.isEmpty,
               outstandingAnswer.isEmpty,
               (!hasStaged || nowMs >= lastOfferAttemptMs + 500)
            {
                let t = nowMs + 10
                if let v = drainDueAlarms(upTo: t, isRecovery: true) { return v }
                lastOfferAttemptMs = t
                if let v = doStep(
                    .offer(
                        id: uuids.next(),
                        ticket: uuids.next(),
                        peer: TestFixtures.peerID,
                        revision: rev,
                        session: uuids.next(),
                        boundary: TestFixtures.receiverBoundary,
                        sdp: TestFixtures.offerSDP
                    ),
                    at: t,
                    isRecovery: true
                ) { return v }
                continue
            }

            // 6. Advance to earliest scheduled alarm (so stalled/blocked links or retries expire cleanly).
            var earliestIdx: Int?
            for (i, item) in scheduled.enumerated() {
                if let bi = earliestIdx {
                    let b = scheduled[bi].alarm
                    if item.alarm.dueMs < b.dueMs || (item.alarm.dueMs == b.dueMs && item.alarm.token < b.token) {
                        earliestIdx = i
                    }
                } else {
                    earliestIdx = i
                }
            }
            guard let bi = earliestIdx else { break }
            let item = scheduled.remove(at: bi)
            if item.alarm.dueMs > healDeadline { break }
            if let v = doStep(.fired(epoch: item.epoch, item.alarm), at: max(nowMs, item.alarm.dueMs), isRecovery: true) { return v }
        }

        if let v = drainDueAlarms(upTo: min(nowMs, healDeadline), isRecovery: true) { return v }
        if isReceiverHealed() {
            return nil
        }
        return "Liveness failure: Receiver did not route fresh post-heal audio within 20s (asleep=\(machine.state.asleep), routed=\(String(describing: machine.routedLinkID)), active=\(String(describing: machine.state.active?.phase)), staged=\(String(describing: machine.state.staged?.phase)), output=\(machine.state.output))"
    }

    static func shrinkReceiverSteps(_ original: [ReceiverStep], targetCategory: String? = nil) -> [ReceiverStep] {
        guard let initialErr = evaluateReceiverSteps(original) else { return original }
        let wantCat = targetCategory ?? failureCategory(from: initialErr)
        func matches(_ candidate: [ReceiverStep]) -> Bool {
            guard let err = evaluateReceiverSteps(candidate) else { return false }
            return failureCategory(from: err) == wantCat
        }

        var best = original
        var changed = true
        while changed && best.count > 1 {
            changed = false
            var chunk = max(1, best.count / 2)
            while chunk >= 1 {
                var i = 0
                while i + chunk <= best.count {
                    var candidate = best
                    candidate.removeSubrange(i..<(i + chunk))
                    if !candidate.isEmpty && matches(candidate) {
                        best = candidate
                        changed = true
                    } else {
                        i += chunk
                    }
                }
                if chunk == 1 { break }
                chunk /= 2
            }
        }
        return best
    }

    // MARK: - Two-Machine Asymmetric Failure Explorer & Shrinker

    enum TwoMachineFaultAction: Equatable, Sendable {
        case dropMacVerification(activeSlot: Bool, restoreAfterMs: UInt64?)
        case dropIPadVerification(activeSlot: Bool, restoreAfterMs: UInt64?)
        case dropOneDirection(senderToReceiver: Bool, durationMs: UInt64)
        case dropControlOnly(senderToReceiver: Bool, receiverToSender: Bool, durationMs: UInt64)
        case dropAudioOnly(durationMs: UInt64)
        case pathChanged(receiverSide: Bool, senderSide: Bool)
        case capturePause(pauseIdx: Int, resumeAfterMs: UInt64?)
        case muteToggle(Bool)
        case macSleep(wakeAfterMs: UInt64)
        case macOutputProblem(missing: Bool, returnAfterMs: UInt64)
        case listenerPortInUse
        case dropNextAnswer(silent: Bool)
        case blackout(durationMs: UInt64)
        case revokeCredential(onReceiver: Bool)
        case terminalCapture
    }

    struct TwoMachineScheduledFault: Equatable, Sendable {
        let atMs: UInt64
        let action: TwoMachineFaultAction
    }

    struct TwoMachineScenario: Equatable, Sendable {
        let seed: UInt64
        let oneWayDelayMs: UInt64
        let jitterMs: UInt64
        let baseLossPercent: Int
        let chaosEndMs: UInt64
        let faults: [TwoMachineScheduledFault]
        let senderCallbackOrder: SenderCallbackOrder
        let senderApplySchedule: SenderApplySchedule

        init(
            seed: UInt64,
            oneWayDelayMs: UInt64,
            jitterMs: UInt64,
            baseLossPercent: Int,
            chaosEndMs: UInt64,
            faults: [TwoMachineScheduledFault],
            senderCallbackOrder: SenderCallbackOrder = .transportBeforeChannelOpen,
            senderApplySchedule: SenderApplySchedule = .completeBeforeICE
        ) {
            self.seed = seed
            self.oneWayDelayMs = oneWayDelayMs
            self.jitterMs = jitterMs
            self.baseLossPercent = baseLossPercent
            self.chaosEndMs = chaosEndMs
            self.faults = faults
            self.senderCallbackOrder = senderCallbackOrder
            self.senderApplySchedule = senderApplySchedule
        }
    }

    static func generateTwoMachineScenario(seed: UInt64) -> TwoMachineScenario {
        var rng = SeededRNG(seed: seed)
        let oneWay = rng.nextInt(in: 20...130)
        let jitter = rng.nextInt(in: 0...15)
        let lossPct = Int(rng.nextInt(in: 0...6))
        let chaosEnd: UInt64 = rng.nextInt(in: 6_000...12_000)
        let faultCount = Int(rng.nextInt(in: 3...8))

        var faults: [TwoMachineScheduledFault] = []
        for _ in 0..<faultCount {
            let atMs = rng.nextInt(in: 600...(chaosEnd - 500))
            let roll = rng.nextInt(in: 0...99)
            let act: TwoMachineFaultAction
            switch roll {
            case 0...14:
                let restore: UInt64? = rng.nextInt(in: 0...1) == 0 ? nil : rng.nextInt(in: 1_000...4_000)
                act = .dropMacVerification(activeSlot: rng.nextInt(in: 0...3) < 3, restoreAfterMs: restore)
            case 15...26:
                let restore: UInt64? = rng.nextInt(in: 0...1) == 0 ? nil : rng.nextInt(in: 1_000...4_000)
                act = .dropIPadVerification(activeSlot: rng.nextInt(in: 0...3) < 3, restoreAfterMs: restore)
            case 27...38:
                act = .dropOneDirection(senderToReceiver: rng.nextInt(in: 0...1) == 0, durationMs: rng.nextInt(in: 1_500...4_500))
            case 39...52:
                let dir = rng.nextInt(in: 0...2)
                act = .dropControlOnly(senderToReceiver: dir != 1, receiverToSender: dir != 0, durationMs: rng.nextInt(in: 2_000...5_000))
            case 53...64:
                act = .dropAudioOnly(durationMs: rng.nextInt(in: 2_000...4_500))
            case 65...73:
                let mode = rng.nextInt(in: 0...2)
                act = .pathChanged(receiverSide: mode != 1, senderSide: mode != 0)
            case 74...82:
                let resume: UInt64? = rng.nextInt(in: 0...3) == 0 ? nil : rng.nextInt(in: 800...3_500)
                act = .capturePause(pauseIdx: Int(rng.nextInt(in: 0...5)), resumeAfterMs: resume)
            case 83...86:
                act = .muteToggle(rng.nextInt(in: 0...1) == 0)
            case 87...89:
                act = .macSleep(wakeAfterMs: rng.nextInt(in: 1_000...3_000))
            case 90...92:
                act = .macOutputProblem(missing: rng.nextInt(in: 0...1) == 0, returnAfterMs: rng.nextInt(in: 1_000...3_000))
            case 93...94:
                act = .dropNextAnswer(silent: rng.nextInt(in: 0...1) == 0)
            case 95...96:
                act = .blackout(durationMs: rng.nextInt(in: 1_500...4_000))
            case 97:
                act = .listenerPortInUse
            case 98:
                act = .revokeCredential(onReceiver: rng.nextInt(in: 0...1) == 0)
            default:
                act = .terminalCapture
            }
            faults.append(TwoMachineScheduledFault(atMs: atMs, action: act))
        }
        faults.sort { $0.atMs < $1.atMs }

        let callbackOrder: SenderCallbackOrder = (rng.nextInt(in: 0...99) < 30)
            ? .channelOpenBeforeTransport(transportDelayMs: rng.nextInt(in: 80...350))
            : .transportBeforeChannelOpen

        let applyRoll = rng.nextInt(in: 0...99)
        let concurrentApplyDelay = min(UInt64(1_400), oneWay * 8 + 220)
        let applySchedule: SenderApplySchedule
        switch applyRoll {
        case 0...19:
            applySchedule = .concurrentWithICE(applyDelayMs: concurrentApplyDelay, outcome: .success)
        case 20...24:
            applySchedule = .concurrentWithICE(applyDelayMs: concurrentApplyDelay, outcome: .failure(.malformed), oneShot: true)
        case 25...29:
            applySchedule = .concurrentWithICE(
                applyDelayMs: concurrentApplyDelay,
                outcome: .success,
                closeAfterChannelOpenMs: 100,
                closeFailure: .unavailable,
                oneShot: true
            )
        default:
            applySchedule = .completeBeforeICE
        }

        return TwoMachineScenario(
            seed: seed,
            oneWayDelayMs: oneWay,
            jitterMs: jitter,
            baseLossPercent: lossPct,
            chaosEndMs: chaosEnd,
            faults: faults,
            senderCallbackOrder: callbackOrder,
            senderApplySchedule: applySchedule
        )
    }

    static func evaluateTwoMachineScenario(_ scenario: TwoMachineScenario) -> String? {
        evaluateTwoMachineScenario(scenario, makeSender: { SenderMachine() }, makeReceiver: { ReceiverMachine() })
    }

    static func evaluateTwoMachineScenario<S: InspectableSender, R: InspectableReceiver>(
        _ scenario: TwoMachineScenario,
        makeSender: () -> S,
        makeReceiver: () -> R,
        configureSim: ((TwoMachineSimulatorBase<S, R>) -> Void)? = nil
    ) -> String? {
        var config = NetworkConfig()
        config.oneWayDelayMs = scenario.oneWayDelayMs
        config.jitterMs = scenario.jitterMs
        config.lossRate = Double(scenario.baseLossPercent) / 100.0
        config.senderCallbackOrder = scenario.senderCallbackOrder
        config.senderApplySchedule = scenario.senderApplySchedule
        config.recordPacketTimelines = false

        let sim = TwoMachineSimulatorBase(seed: scenario.seed, config: config, sender: makeSender(), receiver: makeReceiver())
        configureSim?(sim)
        sim.bootBoth()

        // Track expected terminal causes actually injected by this scenario.
        var injectedSenderCredentialRevoke = false
        var injectedReceiverCredentialRevoke = false
        var injectedTerminalCapture = false

        let pauses: [CaptureEvent] = [
            .recovering,
            .interrupted,
            .starting,
            .noInputAvailable,
            .microphoneCoveredOrMuted,
            .needsForeground,
        ]

        for fault in scenario.faults {
            sim.scheduleCustom(at: fault.atMs) {
                switch fault.action {
                case let .dropMacVerification(activeSlot, restoreAfterMs):
                    let target = activeSlot ? (sim.receiver.state.active?.id ?? sim.receiver.state.staged?.id) : (sim.receiver.state.staged?.id ?? sim.receiver.state.active?.id)
                    if let rID = target {
                        sim.dropVerificationOnReceiver(linkID: rID)
                        if let delay = restoreAfterMs {
                            sim.scheduleCustom(at: sim.nowMs + delay) {
                                sim.restoreVerificationOnReceiver(linkID: rID)
                            }
                        }
                    }
                case let .dropIPadVerification(activeSlot, restoreAfterMs):
                    let target = activeSlot ? (sim.sender.state.active?.id ?? sim.sender.state.staged?.id) : (sim.sender.state.staged?.id ?? sim.sender.state.active?.id)
                    if let sID = target {
                        sim.dropVerificationOnSender(linkID: sID)
                        if let delay = restoreAfterMs {
                            sim.scheduleCustom(at: sim.nowMs + delay) {
                                sim.restoreVerificationOnSender(linkID: sID)
                            }
                        }
                    }
                case let .dropOneDirection(s2r, durationMs):
                    if s2r { sim.faults.dropSenderToReceiverAll = true }
                    else { sim.faults.dropReceiverToSenderAll = true }
                    sim.scheduleCustom(at: sim.nowMs + durationMs) {
                        if s2r { sim.faults.dropSenderToReceiverAll = false }
                        else { sim.faults.dropReceiverToSenderAll = false }
                    }
                case let .dropControlOnly(s2r, r2s, durationMs):
                    if s2r { sim.faults.dropSenderToReceiverCtl = true }
                    if r2s { sim.faults.dropReceiverToSenderCtl = true }
                    sim.scheduleCustom(at: sim.nowMs + durationMs) {
                        if s2r { sim.faults.dropSenderToReceiverCtl = false }
                        if r2s { sim.faults.dropReceiverToSenderCtl = false }
                    }
                case let .dropAudioOnly(durationMs):
                    sim.faults.dropAudioRTP = true
                    sim.scheduleCustom(at: sim.nowMs + durationMs) {
                        sim.faults.dropAudioRTP = false
                    }
                case let .pathChanged(receiverSide, senderSide):
                    if receiverSide { sim.stepReceiver(.pathChanged) }
                    if senderSide { sim.stepSender(.pathChanged) }
                case let .capturePause(pauseIdx, resumeAfterMs):
                    guard sim.sender.state.wanted else { return }
                    let ep = sim.sender.state.epoch
                    let p = pauses[pauseIdx % pauses.count]
                    if p == .needsForeground { sim.stepSender(.foreground(false)) }
                    sim.stepSender(.capture(ep, p))
                    if let delay = resumeAfterMs {
                        sim.scheduleCustom(at: sim.nowMs + delay) {
                            guard sim.sender.state.wanted, sim.sender.state.epoch == ep else { return }
                            if p == .needsForeground {
                                sim.stepSender(.foreground(true))
                            } else {
                                sim.stepSender(.capture(ep, .running))
                            }
                        }
                    }
                case let .muteToggle(m):
                    sim.stepSender(.mute(m))
                case let .macSleep(wakeAfterMs):
                    sim.stepReceiver(.sleep)
                    sim.scheduleCustom(at: sim.nowMs + wakeAfterMs) {
                        sim.stepReceiver(.wake)
                    }
                case let .macOutputProblem(missing, returnAfterMs):
                    guard !sim.receiver.state.asleep else { return }
                    let tok = sim.receiver.state.outputToken
                    sim.stepReceiver(.output(token: tok, missing ? .deviceMissing : .failed("err")))
                    sim.scheduleCustom(at: sim.nowMs + returnAfterMs) {
                        sim.stepReceiver(.deviceReturned)
                    }
                case .listenerPortInUse:
                    guard !sim.receiver.state.asleep else { return }
                    let tok = sim.receiver.state.listenerToken
                    sim.stepReceiver(.listener(token: tok, .portInUse(Timing.defaultPort), invalidLinks: []))
                case let .dropNextAnswer(silent):
                    sim.config.dropNextAnswers += 1
                    sim.config.answerDropMode = silent ? .silentWireDrop : .tcpWriteFailure
                case let .blackout(durationMs):
                    sim.config.blackouts.append(BlackoutWindow(startMs: sim.nowMs, networkReturnMs: sim.nowMs + durationMs))
                case let .revokeCredential(onReceiver):
                    if onReceiver {
                        injectedReceiverCredentialRevoke = true
                        sim.stepReceiver(.credential(active: nil))
                    } else {
                        injectedSenderCredentialRevoke = true
                        sim.stepSender(.credential(active: nil))
                    }
                case .terminalCapture:
                    guard sim.sender.state.wanted else { return }
                    injectedTerminalCapture = true
                    sim.stepSender(.capture(sim.sender.state.epoch, .hardwareFailure(CaptureFailure(category: .hardwareError))))
                }
            }
        }

        let healAtMs = scenario.chaosEndMs + 5_000
        sim.run(until: healAtMs)

        if let v = sim.firstInvariantViolation {
            return v
        }
        if sim.maxSimultaneousRoutes > 1 || sim.routeInvariantViolations > 0 || sim.audioBeforeVerificationViolations > 0 {
            return "Safety invariant violated (routes=\(sim.maxSimultaneousRoutes), routeViol=\(sim.routeInvariantViolations), audioBeforeVerif=\(sim.audioBeforeVerificationViolations))"
        }

        // Phase 2: Let the network be healthy (never invent progress; let emitted effects drive callbacks!).
        sim.clearAllFaults()
        if sim.receiver.state.asleep {
            sim.stepReceiver(.wake)
        }
        if case .listening = sim.receiver.state.listener {
            // ok
        } else {
            sim.stepReceiver(.boot(Timing.defaultPort))
        }
        if sim.receiver.state.output == .deviceMissing || sim.receiver.state.output == .failed("err") {
            sim.stepReceiver(.deviceReturned)
        }
        if sim.sender.state.wanted {
            if !sim.sender.state.foreground || sim.sender.state.capture == .needsForeground {
                sim.stepSender(.foreground(true))
            }
            // For `.needsForeground`, `.foreground(true)` emits `.retryCapture` which the simulator answers;
            // only external auto-recovering pauses resume directly here.
            if sim.sender.state.capture != .running && sim.sender.state.capture != .needsForeground {
                sim.stepSender(.capture(sim.sender.state.epoch, .running))
            }
        }

        sim.markHealPoint(at: healAtMs)

        func isHaltAuthorizedForInjectedEvents() -> Bool {
            guard !sim.sender.state.wanted else { return false }
            guard let msg = sim.sender.state.message, !msg.isEmpty else { return false }
            guard let cause = sim.senderInvariantChecker.lastHaltCause else { return false }
            if cause == "credential changed" && injectedSenderCredentialRevoke {
                return sim.sender.terminalReason == .credentialRemoved
            }
            if cause.hasPrefix("terminal capture") && injectedTerminalCapture {
                return sim.sender.terminalReason == .failure(.hardwareFailure(CaptureFailure(category: .hardwareError)))
            }
            if injectedReceiverCredentialRevoke {
                if sim.deliveredAuthenticatedRevokedByeCount > 0 {
                    return cause == "revoked bye"
                        && sim.sender.terminalReason == .revokedByMac
                        && msg == "Mac revoked pairing — pair again or tap Start to retry"
                } else {
                    return cause == "repeated notRecognised refusals"
                        && sim.sender.terminalReason == .repeatedlyRefused
                        && msg == "Pair again or tap Start to retry"
                }
            }
            return false
        }

        // ONE unified success predicate used both inside the loop and after the loop!
        // Counts ONLY audible markers created strictly after `healAtMs` on the matching `(linkID, routeGeneration)`.
        func isTwoMachineHealed() -> Bool {
            if !sim.sender.state.wanted {
                return isHaltAuthorizedForInjectedEvents()
            }
            guard let sActive = sim.sender.state.active,
                  let rActive = sim.receiver.state.active,
                  sim.sender.isConnected,
                  !sim.sender.isSeeking,
                  sim.receiver.routedLinkID == rActive.id,
                  rActive.phase == .receiving,
                  sim.receiver.state.output == .running,
                  sActive.session == rActive.session
            else { return false }

            let freshCount = sim.postHealAudibleMarkerCount(
                linkID: rActive.id,
                routeGeneration: sim.currentRouteGeneration
            )
            return freshCount >= 6
        }

        let boundMs: UInt64 = 25_000
        var t = healAtMs
        while t < healAtMs + boundMs {
            t += 500
            sim.run(until: t) // drains ALL due alarms & events <= t before judging!
            if let v = sim.firstInvariantViolation {
                return v
            }
            if isTwoMachineHealed() {
                break
            }
        }

        if let v = sim.firstInvariantViolation {
            return v
        }
        if sim.maxSimultaneousRoutes > 1 || sim.routeInvariantViolations > 0 || sim.audioBeforeVerificationViolations > 0 {
            return "Safety invariant violated after heal (routes=\(sim.maxSimultaneousRoutes), routeViol=\(sim.routeInvariantViolations), audioBeforeVerif=\(sim.audioBeforeVerificationViolations))"
        }
        if sim.maxSenderHealthyWhileMacUnselectedMs > Timing.senderReportDeadlineMs {
            return "Invariant (b) cross-machine: Sender remained healthy for \(sim.maxSenderHealthyWhileMacUnselectedMs) ms (> \(Timing.senderReportDeadlineMs) ms) while Mac did not select the link"
        }
        if sim.maxSenderHealthyPastQualifyingReportMs > Timing.senderReportDeadlineMs {
            return "Invariant (b) cross-machine: Sender remained healthy for \(sim.maxSenderHealthyPastQualifyingReportMs) ms (> \(Timing.senderReportDeadlineMs) ms) past last qualifying selected report"
        }
        if sim.maxSenderHealthyPastQualifyingAudioMs > Timing.senderAudioDeadlineMs {
            return "Invariant (b) cross-machine: Running Sender remained healthy for \(sim.maxSenderHealthyPastQualifyingAudioMs) ms (> \(Timing.senderAudioDeadlineMs) ms) past last qualifying audio advance/resume"
        }

        guard isTwoMachineHealed() else {
            if !sim.sender.state.wanted {
                return "Liveness failure: Unauthorized or unexplained Sender halt (cause=\(String(describing: sim.senderInvariantChecker.lastHaltCause)), msg=\(String(describing: sim.sender.state.message)), injectedSenderRevoke=\(injectedSenderCredentialRevoke), injectedReceiverRevoke=\(injectedReceiverCredentialRevoke), injectedTermCap=\(injectedTerminalCapture))"
            }
            let rID = sim.receiver.routedLinkID
            let freshOnRoute = rID.map {
                sim.postHealAudibleMarkerCount(linkID: $0, routeGeneration: sim.currentRouteGeneration)
            } ?? 0
            return "Liveness failure: Two-machine did not heal within \(boundMs) ms (senderConnected=\(sim.sender.isConnected), seeking=\(sim.sender.isSeeking), routed=\(String(describing: rID)), routeGen=\(sim.currentRouteGeneration), rPhase=\(String(describing: sim.receiver.state.active?.phase)), sessionsMatch=\(sim.sender.state.active?.session == sim.receiver.state.active?.session), freshAudibleOnRoute=\(freshOnRoute))"
        }

        return nil
    }

    static func shrinkTwoMachineScenario(_ original: TwoMachineScenario, targetCategory: String? = nil) -> TwoMachineScenario {
        guard let initialErr = evaluateTwoMachineScenario(original) else { return original }
        let wantCat = targetCategory ?? failureCategory(from: initialErr)
        func matches(_ candidate: TwoMachineScenario) -> Bool {
            guard let err = evaluateTwoMachineScenario(candidate) else { return false }
            return failureCategory(from: err) == wantCat
        }

        var best = original
        var changed = true
        while changed && !best.faults.isEmpty {
            changed = false
            for i in (0..<best.faults.count).reversed() {
                var reduced = best.faults
                reduced.remove(at: i)
                let candidate = TwoMachineScenario(
                    seed: best.seed,
                    oneWayDelayMs: best.oneWayDelayMs,
                    jitterMs: best.jitterMs,
                    baseLossPercent: best.baseLossPercent,
                    chaosEndMs: best.chaosEndMs,
                    faults: reduced,
                    senderCallbackOrder: best.senderCallbackOrder,
                    senderApplySchedule: best.senderApplySchedule
                )
                if matches(candidate) {
                    best = candidate
                    changed = true
                }
            }
        }
        return best
    }

    // MARK: - Parallel Deterministic Explorer Runner

    private struct ExploreSummary {
        let totalSeeds: Int
        let failureCount: Int
        let categoryCounts: [String: Int]
        let firstSeedByCategory: [String: (seed: UInt64, message: String)]
        let eventCoverage: [EventCoverageKind: Int]
    }

    private static func runParallelExplore(
        totalSeeds: Int,
        seedBase: UInt64,
        evaluate: @escaping @Sendable (UInt64, (Event) -> Void) -> String?
    ) -> ExploreSummary {
        let workers = max(1, min(12, ProcessInfo.processInfo.activeProcessorCount))
        let chunkSize = (totalSeeds + workers - 1) / workers

        final class Bucket: @unchecked Sendable {
            var failureCount = 0
            var categoryCounts: [String: Int] = [:]
            var firstSeedByCategory: [String: (seed: UInt64, message: String)] = [:]
            var eventCoverage: [EventCoverageKind: Int] = [:]
        }

        let buckets = (0..<workers).map { _ in Bucket() }
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            let start = w * chunkSize
            let end = min(totalSeeds, start + chunkSize)
            guard start < end else { return }
            let bucket = buckets[w]
            for idx in start..<end {
                let seed = seedBase + UInt64(idx) + 1
                if let failure = evaluate(seed, { ev in
                    bucket.eventCoverage[EventCoverageKind.classify(ev), default: 0] += 1
                }) {
                    bucket.failureCount += 1
                    let cat = failureCategory(from: failure)
                    bucket.categoryCounts[cat, default: 0] += 1
                    if bucket.firstSeedByCategory[cat] == nil {
                        bucket.firstSeedByCategory[cat] = (seed, failure)
                    }
                }
            }
        }

        var totalFailures = 0
        var mergedCounts: [String: Int] = [:]
        var mergedFirst: [String: (seed: UInt64, message: String)] = [:]
        var mergedCoverage: [EventCoverageKind: Int] = [:]
        for bucket in buckets {
            totalFailures += bucket.failureCount
            for (cat, count) in bucket.categoryCounts {
                mergedCounts[cat, default: 0] += count
            }
            for (cat, info) in bucket.firstSeedByCategory {
                if let existing = mergedFirst[cat] {
                    if info.seed < existing.seed {
                        mergedFirst[cat] = info
                    }
                } else {
                    mergedFirst[cat] = info
                }
            }
            for (kind, count) in bucket.eventCoverage {
                mergedCoverage[kind, default: 0] += count
            }
        }

        return ExploreSummary(
            totalSeeds: totalSeeds,
            failureCount: totalFailures,
            categoryCounts: mergedCounts,
            firstSeedByCategory: mergedFirst,
            eventCoverage: mergedCoverage
        )
    }

    private static func assertCompleteEventCoverage(
        _ coverage: [EventCoverageKind: Int],
        machineName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let coveredCount = EventCoverageKind.allCases.filter { (coverage[$0] ?? 0) > 0 }.count
        let minPair = EventCoverageKind.allCases
            .map { ($0, coverage[$0] ?? 0) }
            .min { $0.1 < $1.1 }
        let totalEvents = coverage.values.reduce(0, +)
        print("  [\(machineName)-COVERAGE] cases=\(coveredCount)/\(EventCoverageKind.allCases.count) totalEvents=\(totalEvents) minCase=\(minPair?.0.rawValue ?? "none")(\(minPair?.1 ?? 0))")
        for kind in EventCoverageKind.allCases {
            XCTAssertGreaterThan(
                coverage[kind] ?? 0,
                0,
                "\(machineName) explorer never generated contract event case '\(kind.rawValue)'",
                file: file,
                line: line
            )
        }
    }

    // MARK: - Explorer Tests

    func testExplorer_SenderSingleMachineRandomSequences() {
        let count = Self.isLongExploreEnabled ? 200_000 : 2_000
        let summary = Self.runParallelExplore(totalSeeds: count, seedBase: 1_000_000) { seed, onEvent in
            Self.evaluateSenderSteps(Self.generateSenderSteps(seed: seed), makeMachine: { SenderMachine() }, onEvent: onEvent)
        }
        print("[EXPLORE-SENDER] sequences=\(summary.totalSeeds) failures=\(summary.failureCount) categories=\(summary.categoryCounts.count)")
        Self.assertCompleteEventCoverage(summary.eventCoverage, machineName: "SENDER")
        for (cat, cnt) in summary.categoryCounts.sorted(by: { $0.value > $1.value }) {
            let first = summary.firstSeedByCategory[cat]!
            let shrunk = Self.shrinkSenderSteps(Self.generateSenderSteps(seed: first.seed), targetCategory: cat)
            print("  [SENDER-FAIL] count=\(cnt) firstSeed=\(first.seed) shrunkLen=\(shrunk.count) msg=\(first.message)")
            print("    shrunk=\(shrunk)")
        }
        if !Self.isReportOnlyMode {
            XCTAssertEqual(summary.failureCount, 0, "Sender random explorer found \(summary.failureCount) failures across \(summary.totalSeeds) sequences")
        }
    }

    func testExplorer_ReceiverSingleMachineRandomSequences() {
        let count = Self.isLongExploreEnabled ? 200_000 : 2_000
        let summary = Self.runParallelExplore(totalSeeds: count, seedBase: 2_000_000) { seed, onEvent in
            Self.evaluateReceiverSteps(Self.generateReceiverSteps(seed: seed), makeMachine: { ReceiverMachine() }, onEvent: onEvent)
        }
        print("[EXPLORE-RECEIVER] sequences=\(summary.totalSeeds) failures=\(summary.failureCount) categories=\(summary.categoryCounts.count)")
        Self.assertCompleteEventCoverage(summary.eventCoverage, machineName: "RECEIVER")
        for (cat, cnt) in summary.categoryCounts.sorted(by: { $0.value > $1.value }) {
            let first = summary.firstSeedByCategory[cat]!
            let shrunk = Self.shrinkReceiverSteps(Self.generateReceiverSteps(seed: first.seed), targetCategory: cat)
            print("  [RECEIVER-FAIL] count=\(cnt) firstSeed=\(first.seed) shrunkLen=\(shrunk.count) msg=\(first.message)")
            print("    shrunk=\(shrunk)")
        }
        if !Self.isReportOnlyMode {
            XCTAssertEqual(summary.failureCount, 0, "Receiver random explorer found \(summary.failureCount) failures across \(summary.totalSeeds) sequences")
        }
    }

    func testExplorer_TwoMachineAsymmetricFailureRandomSequences() {
        let count = Self.isLongExploreEnabled ? 5_000 : 100
        let summary = Self.runParallelExplore(totalSeeds: count, seedBase: 3_000_000) { seed, _ in
            Self.evaluateTwoMachineScenario(Self.generateTwoMachineScenario(seed: seed))
        }
        print("[EXPLORE-TWOMACHINE] sequences=\(summary.totalSeeds) failures=\(summary.failureCount) categories=\(summary.categoryCounts.count)")
        for (cat, cnt) in summary.categoryCounts.sorted(by: { $0.value > $1.value }) {
            let first = summary.firstSeedByCategory[cat]!
            let shrunk = Self.shrinkTwoMachineScenario(Self.generateTwoMachineScenario(seed: first.seed), targetCategory: cat)
            print("  [TWOMACHINE-FAIL] count=\(cnt) firstSeed=\(first.seed) shrunkFaults=\(shrunk.faults.count) msg=\(first.message)")
            print("    shrunk=\(shrunk)")
        }
        if !Self.isReportOnlyMode {
            XCTAssertEqual(summary.failureCount, 0, "Two-machine random explorer found \(summary.failureCount) failures across \(summary.totalSeeds) sequences")
        }
    }

    // MARK: - Shrunk Named Regression Tests for Every Pre-Fix Failing Seed Category

    /// Pre-fix Sender seed 1000035 (13,298 pre-fix failures, shrunk to 13 steps):
    /// Unselected health on healthy incumbent A previously renewed .report/.audio deadlines.
    func testRegression_Seed1000035_SenderUnselectedHealthOnIncumbent() {
        XCTAssertNil(Self.evaluateSenderSteps(Self.generateSenderSteps(seed: 1_000_035)))
        let shrunk: [SenderStep] = [
            SenderStep(deltaMs: 0, action: .foreground(true)),
            SenderStep(deltaMs: 0, action: .credential(kind: 0)),
            SenderStep(deltaMs: 0, action: .start(validRev: true)),
            SenderStep(deltaMs: 5, action: .permission(staleEpoch: false, granted: true)),
            SenderStep(deltaMs: 10, action: .capture(staleEpoch: false, stateKind: 3)),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 15, action: .advanceLifecycle),
            SenderStep(deltaMs: 672, action: .linkHealth(target: 0, staleEpoch: false, seqKind: 1, ackKind: 1, rxKind: 1, selected: false, output: true)),
        ]
        XCTAssertNil(Self.evaluateSenderSteps(shrunk))
    }

    /// Pre-fix Receiver seed 2000023 (16,199 pre-fix failures, shrunk to 12 steps):
    /// .pathChanged while routed previously left stale verification usable for playout.
    func testRegression_Seed2000023_ReceiverPathChangedWhileRouted() {
        XCTAssertNil(Self.evaluateReceiverSteps(Self.generateReceiverSteps(seed: 2_000_023)))
        let shrunk: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 418, action: .pathChanged),
            ReceiverStep(deltaMs: 681, action: .advanceLifecycle),
        ]
        XCTAssertNil(Self.evaluateReceiverSteps(shrunk))
    }

    /// Pre-fix Receiver seed 2000019 (3,934 pre-fix failures, shrunk to 11 steps):
    /// .pathChanged while paused & selected previously left stale verification usable for paused selection.
    func testRegression_Seed2000019_ReceiverPathChangedWhilePausedSelected() {
        XCTAssertNil(Self.evaluateReceiverSteps(Self.generateReceiverSteps(seed: 2_000_019)))
        let shrunk: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 426, action: .pathChanged),
            ReceiverStep(deltaMs: 763, action: .linkState(target: 0, staleEpoch: false, seqKind: 1, ackKind: 1, captureKind: 4, muted: false)),
        ]
        XCTAssertNil(Self.evaluateReceiverSteps(shrunk))
    }

    /// Pre-fix Receiver seed 2000008 (12,373 pre-fix failures, shrunk to 11 steps):
    /// Returning from pause to running previously cleared selection without immediate unselected health.
    func testRegression_Seed2000008_ReceiverReturnFromPauseImmediateUnselectedHealth() {
        XCTAssertNil(Self.evaluateReceiverSteps(Self.generateReceiverSteps(seed: 2_000_008)))
        let shrunk: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 99, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 458, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 35, action: .linkState(target: 1, staleEpoch: false, seqKind: 1, ackKind: 1, captureKind: 4, muted: false)),
            ReceiverStep(deltaMs: 486, action: .advanceLifecycle),
        ]
        XCTAssertNil(Self.evaluateReceiverSteps(shrunk))
    }

    /// Pre-fix Receiver seed 2000060 (6,680 pre-fix failures, shrunk to 9 steps — newly discovered by explorer):
    /// Out-of-order .control(.state(knownPause)) before .channelOpen previously promoted B to active A
    /// with monitoring == false, cancelling .verify and leaving zero expiry alarms (Invariant a).
    func testRegression_Seed2000060_ReceiverControlBeforeChannelOpenCannotPromoteUnmonitoredLink() {
        XCTAssertNil(Self.evaluateReceiverSteps(Self.generateReceiverSteps(seed: 2_000_060)))
        let shrunk: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 5, action: .linkState(target: 1, staleEpoch: false, seqKind: 1, ackKind: 1, captureKind: 6, muted: false)),
        ]
        XCTAssertNil(Self.evaluateReceiverSteps(shrunk))
    }

    /// Pre-fix Receiver seeds 2000037, 2001329, 2003331, 2004832, 2006629, 2007679 (221 pre-fix failures across all 6 pauses):
    /// Delayed-control link losing verification and receiving an unverified known pause previously cancelled
    /// .audio with no .sender or .drop remaining.
    func testRegression_Seeds2000037To2007679_ReceiverDelayedControlUnverifiedPauseKeepsDropAlarm() {
        for seed: UInt64 in [2_000_037, 2_001_329, 2_003_331, 2_004_832, 2_006_629, 2_007_679] {
            XCTAssertNil(Self.evaluateReceiverSteps(Self.generateReceiverSteps(seed: seed)), "Regression seed \(seed) failed")
        }
        // Shrunk 15-step reproducer from seed 2003331 (recovering pause after control delay + verification loss):
        let shrunk: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 0, action: .boot(port: Timing.defaultPort)),
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 224, action: .fireScheduled(index: 2, timingKind: 0)),
            ReceiverStep(deltaMs: 98, action: .linkTransport(target: 0, staleEpoch: false, ice: false, dtls: true, boundaryKind: 0)),
            ReceiverStep(deltaMs: 226, action: .linkState(target: 1, staleEpoch: false, seqKind: 1, ackKind: 1, captureKind: 2, muted: false)),
        ]
        XCTAssertNil(Self.evaluateReceiverSteps(shrunk))
    }

    /// Receiver seed 2000001 (shrunk to 12 steps):
    /// Losing verification via .transport(selected: nil) must publish health(selected: false) immediately (Invariant d).
    func testRegression_Seed2000001_ReceiverTransportVerificationLossPublishesUnselectedImmediately() {
        XCTAssertNil(Self.evaluateReceiverSteps(Self.generateReceiverSteps(seed: 2_000_001)))
        let shrunk: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 562, action: .linkTransport(target: 0, staleEpoch: false, ice: true, dtls: true, boundaryKind: 1)),
            ReceiverStep(deltaMs: 105, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 186, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 539, action: .advanceLifecycle),
            ReceiverStep(deltaMs: 456, action: .linkTransport(target: 1, staleEpoch: false, ice: true, dtls: false, boundaryKind: 0)),
        ]
        XCTAssertNil(Self.evaluateReceiverSteps(shrunk))
    }

    /// Pre-fix Two-Machine seeds 3000008, 3000006, 3000002, 3000042 (2,895 pre-fix failures across 5,000 asymmetric sequences):
    /// Verifies both original seeds and shrunk 1-2 fault reproducers pass all invariants and recover cleanly.
    func testRegression_TwoMachinePreFixSeeds3000002_3000006_3000008_3000042() {
        for seed: UInt64 in [3_000_002, 3_000_006, 3_000_008, 3_000_042] {
            XCTAssertNil(Self.evaluateTwoMachineScenario(Self.generateTwoMachineScenario(seed: seed)), "Two-machine seed \(seed) failed")
        }

        // Shrunk 3000008: audio-only drop triggers Receiver audio stall -> unselected health -> Sender must not renew.
        let shrunk3000008 = TwoMachineScenario(
            seed: 3_000_008,
            oneWayDelayMs: 117,
            jitterMs: 2,
            baseLossPercent: 2,
            chaosEndMs: 11_879,
            faults: [TwoMachineScheduledFault(atMs: 3_510, action: .dropAudioOnly(durationMs: 3_411))]
        )
        XCTAssertNil(Self.evaluateTwoMachineScenario(shrunk3000008))

        // Shrunk 3000006: pause (`recovering`) then resume must immediately send selected=false on Receiver.
        let shrunk3000006 = TwoMachineScenario(
            seed: 3_000_006,
            oneWayDelayMs: 110,
            jitterMs: 12,
            baseLossPercent: 4,
            chaosEndMs: 7_020,
            faults: [TwoMachineScheduledFault(atMs: 5_861, action: .capturePause(pauseIdx: 0, resumeAfterMs: 2_442))]
        )
        XCTAssertNil(Self.evaluateTwoMachineScenario(shrunk3000006))

        // Shrunk 3000002: pathChanged while routed must detach and invalidate verification immediately.
        let shrunk3000002 = TwoMachineScenario(
            seed: 3_000_002,
            oneWayDelayMs: 72,
            jitterMs: 15,
            baseLossPercent: 1,
            chaosEndMs: 6_369,
            faults: [TwoMachineScheduledFault(atMs: 4_278, action: .pathChanged(receiverSide: true, senderSide: true))]
        )
        XCTAssertNil(Self.evaluateTwoMachineScenario(shrunk3000002))

        // Shrunk 3000042: pathChanged while paused must clear paused selection immediately.
        let shrunk3000042 = TwoMachineScenario(
            seed: 3_000_042,
            oneWayDelayMs: 127,
            jitterMs: 1,
            baseLossPercent: 0,
            chaosEndMs: 10_905,
            faults: [
                TwoMachineScheduledFault(atMs: 4_870, action: .capturePause(pauseIdx: 4, resumeAfterMs: 2_784)),
                TwoMachineScheduledFault(atMs: 5_778, action: .pathChanged(receiverSide: true, senderSide: true)),
            ]
        )
        XCTAssertNil(Self.evaluateTwoMachineScenario(shrunk3000042))
    }

    /// Receiver dual-link seed 2001943:
    /// Fixed ReceiverMachine passes; the planted stalePauseProof mutation fails under the strict ledger checker.
    func testRegression_Seed2001943_ReceiverStalePauseProofAfterPathChanged() {
        let steps = Self.generateReceiverSteps(seed: 2_001_943)
        XCTAssertNil(Self.evaluateReceiverSteps(steps))
        let faultyResult = Self.evaluateReceiverSteps(steps, makeMachine: { MutatingReceiverMachine(fault: .stalePauseProof) })
        XCTAssertNotNil(faultyResult, "Strict independent checker must catch stalePauseProof on seed 2001943")
    }

    /// Healthy-Phase Fairness regression (Receiver):
    /// 1. Stale-epoch running snapshot on a paused active link must be rejected and MUST NOT suppress
    ///    the genuine fresh running snapshot during recovery.
    /// 2. Stale-epoch `.transport` and `.channelOpen` on a committed link must be rejected and MUST NOT
    ///    pollute readiness tracking.
    /// 3. Fresh running snapshots are repeated periodically every `Timing.senderSnapshotIntervalMs` (1,000 ms)
    ///    during recovery when recovery spans more than 1 s (matching the real sender).
    func testHealthyPhase_RejectsStaleEpochCallbacksAndRepeatsRunningSnapshotsOnReceiver() {
        // 1. Sleep -> wake advances epoch to 1; establish paused active link A; inject stale-epoch (epoch 0)
        //    "running" snapshot; Phase 2 must reject the stale snapshot, send a fresh running snapshot, and heal.
        let staleRunningOnPausedActive: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 0, action: .boot(port: Timing.defaultPort)),
            ReceiverStep(deltaMs: 10, action: .sleep),
            ReceiverStep(deltaMs: 10, action: .wake), // epoch is now 1
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // offer
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // created
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // answerReady
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // output running
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // replied
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // transport verified
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // channelOpen
            // Put link into known pause ("interrupted", captureKind 3 -> active .paused).
            ReceiverStep(deltaMs: 15, action: .linkState(target: 0, staleEpoch: false, seqKind: 1, ackKind: 1, captureKind: 3, muted: false)),
            // Now inject a STALE-EPOCH (epoch 0) "running" snapshot!
            ReceiverStep(deltaMs: 15, action: .linkState(target: 0, staleEpoch: true, seqKind: 1, ackKind: 1, captureKind: 0, muted: false)),
        ]
        var recoveryRunningTimes: [UInt64] = []
        let err1 = Self.evaluateReceiverSteps(
            staleRunningOnPausedActive,
            makeMachine: { ReceiverMachine() },
            checkInvariants: true,
            onRecoveryEvent: { t, ev in
                if case .link(_, _, .control(.state(_, _, capture: "running", _, _))) = ev {
                    recoveryRunningTimes.append(t)
                }
            }
        )
        XCTAssertNil(err1, "Stale-epoch running snapshot on paused active link must not block recovery: \(err1 ?? "")")
        XCTAssertGreaterThanOrEqual(recoveryRunningTimes.count, 1, "Phase 2 must deliver a genuine fresh running snapshot")
        XCTAssertNil(
            Self.evaluateReceiverSteps(staleRunningOnPausedActive, makeMachine: { ReceiverMachine() }, checkInvariants: false),
            "Healthy phase must also work cleanly with checkInvariants == false"
        )

        // 2. Stale-epoch `.transport` and `.channelOpen` on a committed epoch-1 link must be rejected so
        //    Phase 2 still sends genuine epoch-1 `.transport` and `.channelOpen` and heals cleanly.
        let staleTransportAndChannel: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 0, action: .boot(port: Timing.defaultPort)),
            ReceiverStep(deltaMs: 10, action: .sleep),
            ReceiverStep(deltaMs: 10, action: .wake), // epoch is now 1
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // offer
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // created
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // answerReady
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // output running
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // replied
            // Inject stale-epoch (epoch 0) verified transport and channelOpen!
            ReceiverStep(deltaMs: 15, action: .linkTransport(target: 1, staleEpoch: true, ice: true, dtls: true, boundaryKind: 1)),
            ReceiverStep(deltaMs: 15, action: .linkChannelOpen(target: 1, staleEpoch: true)),
        ]
        XCTAssertNil(Self.evaluateReceiverSteps(staleTransportAndChannel))
        XCTAssertNil(Self.evaluateReceiverSteps(staleTransportAndChannel, makeMachine: { ReceiverMachine() }, checkInvariants: false))

        // 3. When recovery spans > 1,000 ms (here output is `.deviceMissing` and `.deviceReturned` is ignored
        //    so Receiver waits for its 2,000 ms `.outputRetry` alarm), Phase 2 must repeat fresh running snapshots
        //    at the 1,000 ms real-sender cadence while recovering!
        struct IgnoreDeviceReturnedReceiver: InspectableReceiver {
            var inner = ReceiverMachine()
            var state: MachineState { inner.state }
            var routedLinkID: UUID? { inner.routedLinkID }
            var controlDelayedLinks: Set<UUID> { inner.controlDelayedLinks }
            var activeStallCause: ReceiverStallCause? { inner.activeStallCause }
            var pendingMuteRequest: ReceiverPendingMuteRequest? { inner.pendingMuteRequest }
            var lastMuteError: ReceiverMuteError? { inner.lastMuteError }
            var canRequestMute: Bool { inner.canRequestMute }
            mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
                if case .deviceReturned = event {
                    return []
                }
                return inner.step(event, nowMs: nowMs, newID: newID)
            }
        }

        let slowOutputRecovery: [ReceiverStep] = [
            ReceiverStep(deltaMs: 0, action: .credential(kind: 0)),
            ReceiverStep(deltaMs: 0, action: .boot(port: Timing.defaultPort)),
            ReceiverStep(deltaMs: 10, action: .listenerResult(staleToken: false, stateKind: 0, invalidKind: 0)),
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // offer
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // created
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // answerReady
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // output running
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // replied
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // transport verified
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // channelOpen
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // running
            ReceiverStep(deltaMs: 15, action: .advanceLifecycle), // packets -> routed active A
            // Output goes missing -> arms 2,000 ms .outputRetry alarm!
            ReceiverStep(deltaMs: 15, action: .output(staleToken: false, stateKind: 2)),
        ]
        var periodicSnapshotTimes: [UInt64] = []
        let err3 = Self.evaluateReceiverSteps(
            slowOutputRecovery,
            makeMachine: { IgnoreDeviceReturnedReceiver() },
            checkInvariants: false,
            onRecoveryEvent: { t, ev in
                if case .link(_, _, .control(.state(_, _, capture: "running", _, _))) = ev {
                    periodicSnapshotTimes.append(t)
                }
            }
        )
        XCTAssertNil(err3, "Receiver recovery waiting for 2s outputRetry must heal cleanly: \(err3 ?? "")")
        XCTAssertGreaterThanOrEqual(
            periodicSnapshotTimes.count,
            2,
            "Phase 2 must repeat fresh running snapshots during multi-second recovery (got \(periodicSnapshotTimes))"
        )
        if periodicSnapshotTimes.count >= 2 {
            let delta = periodicSnapshotTimes[1] - periodicSnapshotTimes[0]
            XCTAssertGreaterThanOrEqual(delta, Timing.senderSnapshotIntervalMs)
            XCTAssertLessThanOrEqual(delta, Timing.senderSnapshotIntervalMs + 50)
        }
    }

    /// Healthy-Phase Fairness regression (Sender):
    /// Stale-epoch `.transport` and `.channelOpen`, plus premature `.transport`/`.channelOpen` during `.opening`,
    /// must be rejected and MUST NOT pollute readiness tracking for the genuine epoch's link.
    func testHealthyPhase_RejectsStaleEpochAndOpeningCallbacksOnSender() {
        // 1. Start (epoch 1) -> stop (epoch 2) -> start (epoch 3) -> apply link -> inject stale-epoch (epoch 2)
        //    verified transport & channelOpen -> Phase 2 must reject them and still send epoch-3 readiness!
        let staleEpochReadiness: [SenderStep] = [
            SenderStep(deltaMs: 0, action: .foreground(true)),
            SenderStep(deltaMs: 0, action: .credential(kind: 0)),
            SenderStep(deltaMs: 0, action: .start(validRev: true)), // epoch 1
            SenderStep(deltaMs: 10, action: .stop), // epoch 2
            SenderStep(deltaMs: 10, action: .start(validRev: true)), // epoch 3
            SenderStep(deltaMs: 5, action: .permission(staleEpoch: false, granted: true)),
            SenderStep(deltaMs: 10, action: .capture(staleEpoch: false, stateKind: 3)), // .running -> .open
            SenderStep(deltaMs: 15, action: .advanceLifecycle), // opened
            SenderStep(deltaMs: 15, action: .advanceLifecycle), // created
            SenderStep(deltaMs: 15, action: .advanceLifecycle), // prepared
            SenderStep(deltaMs: 15, action: .advanceLifecycle), // negotiated
            SenderStep(deltaMs: 15, action: .advanceLifecycle), // applied
            // Inject stale-epoch (epoch 2) transport + channelOpen!
            SenderStep(deltaMs: 15, action: .linkTransport(target: 1, staleEpoch: true, ice: true, dtls: true, boundaryKind: 1)),
            SenderStep(deltaMs: 15, action: .linkChannelOpen(target: 1, staleEpoch: true)),
        ]
        XCTAssertNil(Self.evaluateSenderSteps(staleEpochReadiness))
        XCTAssertNil(Self.evaluateSenderSteps(staleEpochReadiness, makeMachine: { SenderMachine() }, checkInvariants: false))

        // 2. Premature `.transport` and `.channelOpen` while staged link is still in `.opening` must be rejected
        //    by the harness just as SenderMachine ignores them!
        let openingPhaseReadiness: [SenderStep] = [
            SenderStep(deltaMs: 0, action: .foreground(true)),
            SenderStep(deltaMs: 0, action: .credential(kind: 0)),
            SenderStep(deltaMs: 0, action: .start(validRev: true)),
            SenderStep(deltaMs: 5, action: .permission(staleEpoch: false, granted: true)),
            SenderStep(deltaMs: 10, action: .capture(staleEpoch: false, stateKind: 3)), // staged in .opening
            SenderStep(deltaMs: 10, action: .linkTransport(target: 1, staleEpoch: false, ice: true, dtls: true, boundaryKind: 1)),
            SenderStep(deltaMs: 10, action: .linkChannelOpen(target: 1, staleEpoch: false)),
        ]
        XCTAssertNil(Self.evaluateSenderSteps(openingPhaseReadiness))
        XCTAssertNil(Self.evaluateSenderSteps(openingPhaseReadiness, makeMachine: { SenderMachine() }, checkInvariants: false))
    }

    /// Seed 1058410 split into the two control-channel provenance cases:
    ///   (1) Authenticated early control (`.channelOpen` BEFORE `bye("revoked")` during `.applying`, both with
    ///       and without prior `.transport` verification): `.applied(.success)` halts immediately WITHOUT any `.gate(true)`.
    ///   (2) Unauthenticated early control (`bye("revoked")` BEFORE `.channelOpen` during `.applying`, exact seed 1058410):
    ///       dropped at receipt, never buffered, never acquires authentication when `.channelOpen` arrives later,
    ///       and NEVER causes terminal revocation.
    func testRegression_Seed1058410_SplitIntoAuthenticatedAndUnauthenticatedEarlyControlCases() {
        // Full original seed 1058410 must pass with zero invariant violations.
        XCTAssertNil(Self.evaluateSenderSteps(Self.generateSenderSteps(seed: 1_058_410)))

        // Case 1a: Authenticated early control WITH prior verified transport (channelOpen BEFORE bye("revoked") during .applying).
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_000)
            let ep = driver.machine.state.epoch
            _ = step(.permission(ep, granted: true), at: 1_005)
            _ = step(.capture(ep, .running), at: 1_010)
            let bID = driver.machine.state.staged!.id
            _ = step(.link(epoch: ep, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
            _ = step(.link(epoch: ep, id: bID, .created(.success(()))), at: 1_030)
            _ = step(.link(epoch: ep, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
            _ = step(.link(epoch: ep, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
            _ = step(.link(epoch: ep, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: 1_055)
            _ = step(.link(epoch: ep, id: bID, .channelOpen), at: 1_056)
            _ = step(.link(epoch: ep, id: bID, .control(.bye(seq: 1, reason: "revoked"))), at: 1_058)

            let applyEff = step(.link(epoch: ep, id: bID, .applied(.success(()))), at: 1_060)
            XCTAssertFalse(driver.machine.state.wanted, "Authenticated early bye(\"revoked\") must halt on apply")
            XCTAssertEqual(driver.machine.state.message, "Mac revoked pairing — pair again or tap Start to retry")
            XCTAssertFalse(
                applyEff.contains { if case .link(_, _, .gate(true)) = $0 { return true }; return false },
                "Must halt WITHOUT ever opening any gate"
            )
            XCTAssertTrue(applyEff.contains(.stop(ep)))
        }

        // Case 1b: Authenticated early control WITHOUT any prior transport observation (channelOpen -> bye("revoked") during .applying).
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_000)
            let ep = driver.machine.state.epoch
            _ = step(.permission(ep, granted: true), at: 1_005)
            _ = step(.capture(ep, .running), at: 1_010)
            let bID = driver.machine.state.staged!.id
            _ = step(.link(epoch: ep, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
            _ = step(.link(epoch: ep, id: bID, .created(.success(()))), at: 1_030)
            _ = step(.link(epoch: ep, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
            _ = step(.link(epoch: ep, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
            _ = step(.link(epoch: ep, id: bID, .channelOpen), at: 1_056)
            _ = step(.link(epoch: ep, id: bID, .control(.bye(seq: 1, reason: "revoked"))), at: 1_058)

            let applyEff = step(.link(epoch: ep, id: bID, .applied(.success(()))), at: 1_060)
            XCTAssertFalse(driver.machine.state.wanted, "Authenticated early bye(\"revoked\") before transport must halt on apply")
            XCTAssertEqual(driver.machine.state.message, "Mac revoked pairing — pair again or tap Start to retry")
            XCTAssertFalse(
                applyEff.contains { if case .link(_, _, .gate(true)) = $0 { return true }; return false },
                "Must halt WITHOUT ever opening any gate"
            )
            XCTAssertTrue(applyEff.contains(.stop(ep)))
        }

        // Case 2: Unauthenticated pre-channelOpen control during .applying (exact seed 1058410 order):
        // transport -> bye("revoked") BEFORE .channelOpen -> .channelOpen -> .applied(.success).
        // Must NEVER buffer the pre-channelOpen control and NEVER cause terminal revocation!
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_000)
            let ep = driver.machine.state.epoch
            _ = step(.permission(ep, granted: true), at: 1_005)
            _ = step(.capture(ep, .running), at: 1_263)
            let bID = driver.machine.state.staged!.id
            _ = step(.link(epoch: ep, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_626)
            _ = step(.link(epoch: ep, id: bID, .created(.success(()))), at: 1_845)
            _ = step(.link(epoch: ep, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 2_157)
            _ = step(.link(epoch: ep, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 2_162)
            _ = step(.link(epoch: ep, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: 2_601)
            // Contract violation: bye("revoked") BEFORE .channelOpen!
            let droppedEff = step(.link(epoch: ep, id: bID, .control(.bye(seq: 1, reason: "revoked"))), at: 3_264)
            XCTAssertTrue(droppedEff.isEmpty)
            _ = step(.link(epoch: ep, id: bID, .channelOpen), at: 3_924)

            let applyEff = step(.link(epoch: ep, id: bID, .applied(.success(()))), at: 3_930)
            XCTAssertTrue(driver.machine.state.wanted, "Pre-channelOpen control must never cause terminal revocation")
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.seen, 0)
            XCTAssertTrue(applyEff.contains(.link(epoch: ep, id: bID, .gate(true))))
        }

        // Also run the shrunk 12-step explorer trace through evaluateSenderSteps (including healthy Phase 2).
        let shrunkUnauthenticated: [SenderStep] = [
            SenderStep(deltaMs: 0, action: .foreground(true)),
            SenderStep(deltaMs: 0, action: .credential(kind: 0)),
            SenderStep(deltaMs: 0, action: .start(validRev: true)),
            SenderStep(deltaMs: 5, action: .permission(staleEpoch: false, granted: true)),
            SenderStep(deltaMs: 258, action: .capture(staleEpoch: false, stateKind: 3)),
            SenderStep(deltaMs: 363, action: .advanceLifecycle),
            SenderStep(deltaMs: 219, action: .advanceLifecycle),
            SenderStep(deltaMs: 312, action: .advanceLifecycle),
            SenderStep(deltaMs: 5, action: .advanceLifecycle),
            SenderStep(deltaMs: 439, action: .linkTransport(target: 0, staleEpoch: false, ice: true, dtls: true, boundaryKind: 1)),
            SenderStep(deltaMs: 663, action: .linkBye(target: 0, staleEpoch: false, seqKind: 1, reasonIdx: 2)),
            SenderStep(deltaMs: 660, action: .linkChannelOpen(target: 0, staleEpoch: false)),
        ]
        XCTAssertNil(Self.evaluateSenderSteps(shrunkUnauthenticated))

        let shrunkAuthenticated: [SenderStep] = [
            SenderStep(deltaMs: 0, action: .foreground(true)),
            SenderStep(deltaMs: 0, action: .credential(kind: 0)),
            SenderStep(deltaMs: 0, action: .start(validRev: true)),
            SenderStep(deltaMs: 5, action: .permission(staleEpoch: false, granted: true)),
            SenderStep(deltaMs: 258, action: .capture(staleEpoch: false, stateKind: 3)),
            SenderStep(deltaMs: 363, action: .advanceLifecycle),
            SenderStep(deltaMs: 219, action: .advanceLifecycle),
            SenderStep(deltaMs: 312, action: .advanceLifecycle),
            SenderStep(deltaMs: 5, action: .advanceLifecycle),
            SenderStep(deltaMs: 439, action: .linkChannelOpen(target: 0, staleEpoch: false)),
            SenderStep(deltaMs: 663, action: .linkBye(target: 0, staleEpoch: false, seqKind: 1, reasonIdx: 2)),
        ]
        XCTAssertNil(Self.evaluateSenderSteps(shrunkAuthenticated))
    }
}
