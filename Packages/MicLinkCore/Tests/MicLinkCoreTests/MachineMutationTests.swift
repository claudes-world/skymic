// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

// MARK: - Test-Only Mutating Wrappers (Zero Fault Switches in Product Code)

enum SenderPlantedFault: String, CaseIterable, Sendable {
    case missingArm
    case alarmPostponedWithoutProgress
    case missingOpen
    case missingCreate
    case missingNegotiate
    case staleAudioProgress
    case spuriousHalt
    case gateKeptOpenOnPathChanged
    case earlyWakePostponed
    case missingAudioWatchdog
    case misclassifiedPauseAsTerminal
    case misclassifiedTerminalAsPause
    case misclassifiedPauseAsRunning
    // Sender state-machine planted faults:
    case staleMuteOnStart
    case staleSettingsOnStart
    case missingApplySettings
    case startCaptureWhileInactive
    case missingRequestPermission
    case missingCheckPermissionStatusOnActivation
    case wrongWaitingStatus
    case revokedByeDoesNotHalt
    case revokedByeBeforeTransportDoesNotHalt
    case controlAcquiresAuthAfterReceipt
    case missingRecheckBoundary
    case postShutdownNotIgnored
    case duplicateStopOnShutdown
    case duplicateCloseOnShutdown
    case wrongTerminalReason
    case dropBufferedControlsOnApply
    case dropBufferedHealthOnApply
}

struct MutatingSenderMachine: InspectableSender {
    var inner = SenderMachine()
    let fault: SenderPlantedFault
    private var stateOverride: MachineState? = nil
    private var forceSendingTrue = false
    private var lastStepNowMs: UInt64 = 0
    private var faultTriggered = false
    private var unauthenticatedBufferedByes: [UUID: [(seq: UInt64, reason: String)]] = [:]

    init(fault: SenderPlantedFault) {
        self.fault = fault
    }

    var state: MachineState {
        stateOverride ?? inner.state
    }

    var isSeeking: Bool {
        let s = state
        return s.wanted && s.seekingSince != nil
    }

    var isConnected: Bool {
        let s = state
        return s.wanted && s.active?.healthy == true
    }

    var connectionStatus: SenderConnectionStatus {
        let s = state
        guard s.wanted else { return .stopped }
        if case .wrongWaitingStatus = fault, !s.captureStarted {
            return .connecting
        }
        if !s.captureStarted {
            if s.permission == .pending { return .waitingForPermission }
            if s.permission == .granted && !s.foreground { return .waitingForActivation }
        }
        if s.active?.healthy == true { return .connected }
        if s.staged?.phase == .verifying { return .verifying }
        return s.everConnected ? .recovering : .connecting
    }

    var terminalReason: SenderTerminalReason? {
        if case .wrongTerminalReason = fault, let actual = inner.terminalReason {
            // Corrupt any non-userStopped halt reason (e.g. reporting repeatedlyRefused on revoked/permissionDenied).
            switch actual {
            case .userStopped:
                return .userStopped
            case .repeatedlyRefused:
                return .revokedByMac
            default:
                return .repeatedlyRefused
            }
        }
        return inner.terminalReason
    }

    func isSending(at nowMs: UInt64) -> Bool {
        if forceSendingTrue {
            return true
        }
        return inner.isSending(at: nowMs)
    }

    mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
        lastStepNowMs = max(lastStepNowMs, nowMs)
        let beforeState = state

        switch fault {
        case .missingArm:
            // Record the alarm in state.alarms (as inner does) while dropping the emitted `.arm` effect!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if let idx = effects.firstIndex(where: {
                if case let .arm(_, a) = $0, a.kind == .report || a.kind == .audio { return true }
                return false
            }) {
                effects.remove(at: idx)
            }
            return effects

        case .alarmPostponedWithoutProgress:
            // On an unselected health for healthy active A, emit .cancel + .arm pushing .report forward
            // AND update stateOverride.alarms to match (so state == emitted, testing progress validation!).
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if case let .link(ep, id, .control(.health(_, _, _, selected: false, _))) = event,
               ep == beforeState.epoch,
               beforeState.active?.id == id,
               beforeState.active?.healthy == true,
               let curReport = inner.state.alarm(kind: .report, link: id)
            {
                var st = inner.state
                st.alarms.remove(curReport)
                let postponed = Alarm(
                    kind: .report,
                    link: id,
                    token: st.nextToken,
                    dueMs: nowMs + Timing.senderReportDeadlineMs + 500
                )
                st.nextToken &+= 1
                st.alarms.insert(postponed)
                stateOverride = st
                effects.append(.cancel(epoch: ep, curReport))
                effects.append(.arm(epoch: ep, postponed))
            }
            return effects

        case .missingOpen:
            // Drop `.open` effect while keeping staged in `.opening`!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            effects.removeAll {
                if case .link(_, _, .open) = $0 { return true }
                return false
            }
            return effects

        case .missingCreate:
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            effects.removeAll {
                if case .link(_, _, .create) = $0 { return true }
                return false
            }
            return effects

        case .missingNegotiate:
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            effects.removeAll {
                if case .link(_, _, .negotiate) = $0 { return true }
                return false
            }
            return effects

        case .staleAudioProgress:
            // After returning from a known pause to `.running` (or losing verification), falsely claim
            // `isSending == true` using stale pre-pause audio progress!
            let effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if case let .capture(ep, .running) = event,
               ep == beforeState.epoch,
               beforeState.wanted,
               beforeState.capture != .running,
               inner.state.active != nil,
               !inner.isSending(at: nowMs)
            {
                forceSendingTrue = true
            } else {
                forceSendingTrue = false
            }
            return effects

        case .spuriousHalt:
            // On an ordinary `.pathChanged` while wanted (NOT a expected halt cause!),
            // cleanly halt with a non-empty reason message!
            if case .pathChanged = event, beforeState.wanted, !faultTriggered {
                faultTriggered = true
                // Drive inner `.stop` so cleanup effects (stop, close, cancel) are completely valid,
                // then add a non-empty reason message to disguise it as an explained halt!
                var effects = inner.step(.stop, nowMs: nowMs, newID: newID)
                var st = inner.state
                st.message = "Spurious path-change halt"
                stateOverride = st
                effects.append(.notify("Spurious path-change halt"))
                return effects
            }
            let effects = inner.step(event, nowMs: nowMs, newID: newID)
            if faultTriggered && !inner.state.wanted {
                var st = inner.state
                st.message = "Spurious path-change halt"
                stateOverride = st
            } else {
                stateOverride = nil
            }
            return effects

        case .gateKeptOpenOnPathChanged:
            // Drop `.gate(false)` on `.pathChanged` so microphone audio stays ungated on path uncertainty.
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if case .pathChanged = event {
                effects.removeAll {
                    if case .link(_, _, .gate(false)) = $0 { return true }
                    return false
                }
            }
            return effects

        case .earlyWakePostponed:
            // On early wake (`nowMs < alarm.dueMs`), postpone the rearmed deadline by +500 ms!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if case let .fired(ep, firedAlarm) = event, nowMs < firedAlarm.dueMs {
                if let idx = effects.firstIndex(where: {
                    if case let .arm(aEp, a) = $0, aEp == ep, a.kind == firedAlarm.kind, a.link == firedAlarm.link {
                        return true
                    }
                    return false
                }) {
                    if case let .arm(aEp, rearmed) = effects[idx] {
                        let shifted = Alarm(kind: rearmed.kind, link: rearmed.link, token: rearmed.token, dueMs: rearmed.dueMs + 500)
                        effects[idx] = .arm(epoch: aEp, shifted)
                        var st = inner.state
                        st.alarms.remove(rearmed)
                        st.alarms.insert(shifted)
                        stateOverride = st
                    }
                }
            }
            return effects

        case .missingAudioWatchdog:
            // Drop `.audio` watchdog from BOTH emitted effects and state.alarms when running active A advances!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if let aID = inner.state.active?.id, inner.state.active?.healthy == true, inner.state.capture == .running {
                if let armIdx = effects.firstIndex(where: {
                    if case let .arm(_, a) = $0, a.kind == .audio, a.link == aID { return true }
                    return false
                }) {
                    if case let .arm(_, armed) = effects[armIdx] {
                        effects.remove(at: armIdx)
                        var st = inner.state
                        st.alarms.remove(armed)
                        stateOverride = st
                    }
                }
            }
            return effects

        case .misclassifiedPauseAsTerminal:
            // Planted capture misclassification: treat known pause `.recovering` as terminal (halts Sender).
            if case let .capture(ep, .recovering) = event, ep == beforeState.epoch, beforeState.wanted {
                let effects = inner.step(.capture(ep, .hardwareFailure(CaptureFailure(category: .hardwareError))), nowMs: nowMs, newID: newID)
                var st = inner.state
                st.capture = .recovering
                stateOverride = st
                return effects
            }
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .misclassifiedTerminalAsPause:
            // Planted capture misclassification: treat terminal `.needsUserStart` as a known pause (does not halt).
            if case let .capture(ep, .needsUserStart) = event, ep == beforeState.epoch, beforeState.wanted {
                var effects = inner.step(.capture(ep, .starting), nowMs: nowMs, newID: newID)
                var st = inner.state
                st.capture = .needsUserStart
                stateOverride = st
                for i in effects.indices {
                    if case let .link(lEp, id, .send(.state(seq, ack, _, muted, muteRev))) = effects[i] {
                        effects[i] = .link(epoch: lEp, id: id, .send(.state(seq: seq, ack: ack, capture: "needsUserStart", muted: muted, muteRev: muteRev)))
                    }
                }
                return effects
            }
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .misclassifiedPauseAsRunning:
            // Planted capture misclassification: treat known pause `.interrupted` as `.running` (keeps audio watchdog).
            if case let .capture(ep, .interrupted) = event, ep == beforeState.epoch, beforeState.wanted {
                let effects = inner.step(.capture(ep, .running), nowMs: nowMs, newID: newID)
                var st = inner.state
                st.capture = .interrupted("")
                stateOverride = st
                return effects
            }
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .staleMuteOnStart:
            // Planted fault: emit .start with muted: false even when machine says muted == true!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            for i in effects.indices {
                if case let .start(ep, s, true) = effects[i] {
                    effects[i] = .start(ep, s, muted: false)
                }
            }
            return effects

        case .staleSettingsOnStart:
            // Planted fault: emit .start with default CaptureSettings() instead of owned captureSettings!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            for i in effects.indices {
                if case let .start(ep, s, m) = effects[i], s != CaptureSettings() {
                    effects[i] = .start(ep, CaptureSettings(), muted: m)
                }
            }
            return effects

        case .missingApplySettings:
            // Planted fault: drop .applySettings when settings change while capture is running!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            effects.removeAll {
                if case .applySettings = $0 { return true }
                return false
            }
            return effects

        case .startCaptureWhileInactive:
            // Planted fault: start capture immediately on permission grant even while app is inactive!
            if case let .permission(ep, granted: true) = event,
               !beforeState.isShutdown,
               ep == beforeState.epoch,
               beforeState.wanted,
               beforeState.permission == .pending,
               !beforeState.foreground
            {
                var effects = inner.step(event, nowMs: nowMs, newID: newID)
                var st = inner.state
                st.captureStarted = true
                stateOverride = st
                effects.append(.start(ep, st.captureSettings, muted: st.muted))
                return effects
            }
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .missingRequestPermission:
            // Planted fault: emit .start directly on Event.start instead of .requestPermission!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if let idx = effects.firstIndex(where: { if case .requestPermission = $0 { return true }; return false }),
               case let .requestPermission(ep) = effects[idx]
            {
                effects[idx] = .start(ep, inner.state.captureSettings, muted: inner.state.muted)
            }
            return effects

        case .missingCheckPermissionStatusOnActivation:
            // Planted fault: drop .checkPermissionStatus on activation while permission is pending!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            effects.removeAll {
                if case .checkPermissionStatus = $0 { return true }
                return false
            }
            return effects

        case .wrongWaitingStatus:
            // Planted fault: handled in `connectionStatus` (reports `.connecting` while waiting for permission/activation).
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .revokedByeDoesNotHalt:
            // Planted fault: treat authenticated bye("revoked") like ordinary bye("close") instead of halting!
            if case let .link(ep, id, .control(.bye(seq, reason: "revoked"))) = event,
               !beforeState.isShutdown,
               ep == beforeState.epoch,
               beforeState.wanted
            {
                stateOverride = nil
                return inner.step(.link(epoch: ep, id: id, .control(.bye(seq: seq, reason: "close"))), nowMs: nowMs, newID: newID)
            }
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .revokedByeBeforeTransportDoesNotHalt:
            // Planted fault #1: require positive DTLS transport observation before halting on bye("revoked")
            // (reproducing the race where channelOpen + bye("revoked") arrives before .transport(dtlsConnected: true)).
            if case let .link(ep, id, .control(.bye(seq, reason: "revoked"))) = event,
               !beforeState.isShutdown,
               ep == beforeState.epoch,
               beforeState.wanted
            {
                let slot = (beforeState.active?.id == id) ? beforeState.active : (beforeState.staged?.id == id ? beforeState.staged : nil)
                if let slot, slot.committed, slot.channel, !slot.dtls {
                    stateOverride = nil
                    return inner.step(.link(epoch: ep, id: id, .control(.bye(seq: seq, reason: "close"))), nowMs: nowMs, newID: newID)
                }
            }
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .controlAcquiresAuthAfterReceipt:
            // Planted fault #2: buffer a pre-.channelOpen bye("revoked") during .applying and retroactively
            // treat it as authenticated once .channelOpen arrives before .applied(.success).
            stateOverride = nil
            if case let .link(ep, id, .control(.bye(seq, reason: "revoked"))) = event,
               !beforeState.isShutdown,
               ep == beforeState.epoch,
               beforeState.wanted,
               let staged = beforeState.staged,
               staged.id == id,
               staged.phase == .applying,
               !staged.channel
            {
                unauthenticatedBufferedByes[id, default: []].append((seq, "revoked"))
                return inner.step(event, nowMs: nowMs, newID: newID)
            }
            if case let .link(ep, id, .applied(.success(()))) = event,
               !beforeState.isShutdown,
               ep == beforeState.epoch,
               beforeState.wanted,
               let staged = beforeState.staged,
               staged.id == id,
               staged.phase == .applying,
               staged.channel,
               let saved = unauthenticatedBufferedByes.removeValue(forKey: id),
               let first = saved.first
            {
                // Retroactively deliver the pre-channelOpen bye right after commit to simulate retroactive auth!
                var effects = inner.step(event, nowMs: nowMs, newID: newID)
                if inner.state.wanted, inner.state.staged?.id == id {
                    let haltEffects = inner.step(.link(epoch: ep, id: id, .control(.bye(seq: first.seq, reason: first.reason))), nowMs: nowMs, newID: newID)
                    effects.append(contentsOf: haltEffects)
                }
                return effects
            }
            if case .stop = event { unauthenticatedBufferedByes.removeAll() }
            if case .shutdown = event { unauthenticatedBufferedByes.removeAll() }
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .missingRecheckBoundary:
            // Planted fault: drop .recheckBoundary on .pathChanged!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            effects.removeAll {
                if case .link(_, _, .recheckBoundary) = $0 { return true }
                return false
            }
            return effects

        case .postShutdownNotIgnored:
            // Planted fault: emit an effect after terminal shutdown!
            let effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if beforeState.isShutdown {
                return [.notify("post-shutdown leak")]
            }
            return effects

        case .duplicateStopOnShutdown:
            // Planted fault: emit duplicate .stop(oldEpoch) on .shutdown!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if case .shutdown = event, let stopEff = effects.first(where: { if case .stop = $0 { return true }; return false }) {
                effects.append(stopEff)
            }
            return effects

        case .duplicateCloseOnShutdown:
            // Planted fault: emit duplicate .link(.close) on .shutdown!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            if case .shutdown = event, let closeEff = effects.first(where: { if case .link(_, _, .close) = $0 { return true }; return false }) {
                effects.append(closeEff)
            }
            return effects

        case .wrongTerminalReason:
            // Planted fault: handled in `terminalReason` getter (misreports non-userStopped terminal reasons).
            stateOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .dropBufferedControlsOnApply:
            // Planted fault: drop post-channelOpen controls arriving during `.applying` so buffered
            // `bye("revoked")` is lost instead of replayed on `.applied(.success)`.
            stateOverride = nil
            if case let .link(ep, id, .control) = event,
               !beforeState.isShutdown,
               ep == beforeState.epoch,
               beforeState.wanted,
               let staged = beforeState.staged,
               staged.id == id,
               staged.phase == .applying,
               staged.channel
            {
                return []
            }
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .dropBufferedHealthOnApply:
            // Planted fault: discard ONLY buffered applying-time `.health` reports while RETAINING
            // buffered `bye("revoked")` and all other controls!
            stateOverride = nil
            if case let .link(ep, id, .control(.health)) = event,
               !beforeState.isShutdown,
               ep == beforeState.epoch,
               beforeState.wanted,
               let staged = beforeState.staged,
               staged.id == id,
               staged.phase == .applying,
               staged.channel
            {
                return []
            }
            return inner.step(event, nowMs: nowMs, newID: newID)
        }
    }
}

enum ReceiverPlantedFault: String, CaseIterable, Sendable {
    case missingArm
    case alarmPostponedWithoutProgress
    case missingCreate
    case missingAnswer
    case missingListen
    case wrongThenRightHealthMessage
    case stalePauseProof
    case staleActivePauseProof
    case staleAudioProgress
    case routeKeptAfterRevocation
    case healthSelectedBeforeRoute
    case missingImmediateUnselectedHealth
    case routeWithoutAudioWatchdog
    case misclassifiedPauseAsTerminal
    case misclassifiedTerminalAsPause
    case misclassifiedPauseAsRunning
    // Receiver state-machine planted faults:
    case missingRecheckBoundary
    case idleBlackHoleMissingIgnored
    case idleBlackHoleArmsRetry
    case postShutdownNotIgnored
    case duplicateCloseOnShutdown
    case duplicateTicketReplyOnShutdown
}

struct MutatingReceiverMachine: InspectableReceiver {
    var inner = ReceiverMachine()
    let fault: ReceiverPlantedFault
    private var stateOverride: MachineState? = nil
    private var routedOverride: UUID?? = nil // .some(nil) overrides to nil; .some(id) overrides to id
    private var preLossPausedStaged: (id: UUID, snapshotMs: UInt64, capture: String)? = nil

    init(fault: ReceiverPlantedFault) {
        self.fault = fault
    }

    var state: MachineState {
        stateOverride ?? inner.state
    }

    var routedLinkID: UUID? {
        if let override = routedOverride { return override }
        return inner.routedLinkID
    }

    var controlDelayedLinks: Set<UUID> {
        inner.controlDelayedLinks
    }

    var activeStallCause: ReceiverStallCause? {
        inner.activeStallCause
    }

    var pendingMuteRequest: ReceiverPendingMuteRequest? {
        inner.pendingMuteRequest
    }

    var lastMuteError: ReceiverMuteError? {
        inner.lastMuteError
    }

    var canRequestMute: Bool {
        inner.canRequestMute
    }

    mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
        let beforeState = state
        let beforeRoute = routedLinkID

        switch fault {
        case .missingArm:
            // Keep `.audio` or `.sender` alarm in state.alarms while dropping the emitted `.arm` effect!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if let idx = effects.firstIndex(where: {
                if case let .arm(_, a) = $0, a.kind == .audio || a.kind == .sender { return true }
                return false
            }) {
                effects.remove(at: idx)
            }
            return effects

        case .alarmPostponedWithoutProgress:
            // On a repeated "running" snapshot while active A is already running, postpone `.audio` by +1000 ms
            // in BOTH emitted effects and state.alarms!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if case let .link(ep, id, .control(.state(_, _, capture, _, _))) = event,
               ep == beforeState.epoch,
               LedgerCaptureTable.isWireRunning(capture),
               beforeState.active?.id == id,
               LedgerCaptureTable.isWireRunning(beforeState.active?.capture),
               let curAudio = inner.state.alarm(kind: .audio, link: id)
            {
                var st = inner.state
                st.alarms.remove(curAudio)
                let shifted = Alarm(kind: .audio, link: id, token: st.nextToken, dueMs: nowMs + Timing.receiverAudioDeadlineMs + 1_000)
                st.nextToken &+= 1
                st.alarms.insert(shifted)
                stateOverride = st
                effects.append(.cancel(epoch: ep, curAudio))
                effects.append(.arm(epoch: ep, shifted))
            }
            return effects

        case .missingCreate:
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            effects.removeAll {
                if case .link(_, _, .create) = $0 { return true }
                return false
            }
            return effects

        case .missingAnswer:
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            effects.removeAll {
                if case .link(_, _, .answer) = $0 { return true }
                return false
            }
            return effects

        case .missingListen:
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            effects.removeAll {
                if case .listen(_, port: .some) = $0 { return true }
                return false
            }
            return effects

        case .wrongThenRightHealthMessage:
            // Emit a WRONG `selected: !selected` health message immediately BEFORE the correct one in the same step!
            let effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            var mutated: [Effect] = []
            var injected = false
            for eff in effects {
                if !injected, case let .link(ep, id, .send(.health(seq, ack, rx, selected, output))) = eff {
                    injected = true
                    mutated.append(.link(epoch: ep, id: id, .send(.health(seq: seq, ack: ack, rx: rx, selected: !selected, output: output))))
                    mutated.append(.link(epoch: ep, id: id, .send(.health(seq: seq &+ 1, ack: ack, rx: rx, selected: selected, output: output))))
                } else {
                    mutated.append(eff)
                }
            }
            return mutated

        case .stalePauseProof:
            // Simulate the stale-pause bug: retain pre-pathChanged / pre-loss paused snapshot on staged B,
            // and promote B when A is removed within 3 s of that stale snapshot (after B re-verifies)!
            if case .pathChanged = event,
               let s = beforeState.staged,
               s.phase == .paused,
               let cap = s.capture,
               let snapMs = s.lastSnapshot
            {
                preLossPausedStaged = (s.id, snapMs, cap)
            } else if case let .link(_, id, .transport(_, _, sel)) = event,
                      sel == nil,
                      let s = beforeState.staged,
                      s.id == id,
                      s.phase == .paused,
                      let cap = s.capture,
                      let snapMs = s.lastSnapshot
            {
                preLossPausedStaged = (s.id, snapMs, cap)
            }

            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil

            // If A was just removed while B is re-verified within 3 s of pre-loss snapshot without fresh proof,
            // spuriously promote staged B to active .paused!
            if let saved = preLossPausedStaged,
               beforeState.active != nil,
               inner.state.active == nil,
               var s = inner.state.staged,
               s.id == saved.id,
               s.isVerified,
               s.monitoring,
               nowMs >= saved.snapshotMs,
               (nowMs - saved.snapshotMs) < Timing.receiverSnapshotMaxAgeMs
            {
                preLossPausedStaged = nil
                var st = inner.state
                if let vAlarm = st.alarm(kind: .verify, link: s.id) {
                    st.alarms.remove(vAlarm)
                    effects.append(.cancel(epoch: st.epoch, vAlarm))
                }
                s.phase = .paused
                s.chosen = true
                s.lastSnapshot = saved.snapshotMs
                s.sent &+= 1
                let seq = s.sent
                st.active = s
                st.staged = nil
                stateOverride = st
                effects.append(.link(epoch: st.epoch, id: s.id, .send(.health(seq: seq, ack: s.seen, rx: s.rx, selected: true, output: st.output == .running))))
            }
            return effects

        case .staleActivePauseProof:
            // On re-verification of active A whose last capture was a known pause (after .pathChanged / loss),
            // falsely restore `.paused` + `chosen = true` without a new verified pause snapshot!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if case let .link(ep, id, .transport(true, true, sel)) = event,
               sel == TestFixtures.receiverBoundary,
               ep == beforeState.epoch,
               beforeState.active?.id == id,
               beforeState.active?.isVerified == false,
               var a = inner.state.active,
               a.id == id,
               a.isVerified,
               a.monitoring,
               LedgerCaptureTable.isWireKnownPause(a.capture),
               a.phase != .paused
            {
                var st = inner.state
                a.phase = .paused
                a.chosen = true
                a.lastSnapshot = nowMs
                a.sent &+= 1
                let seq = a.sent
                st.active = a
                stateOverride = st
                effects.append(.link(epoch: ep, id: id, .send(.health(seq: seq, ack: a.seen, rx: a.rx, selected: true, output: st.output == .running))))
            }
            return effects

        case .staleAudioProgress:
            // When active A (previously running with rx > 0) re-verifies after verification loss WITHOUT
            // a new advancing RTP packet, immediately route A using stale pre-loss audio!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if case let .link(ep, id, .transport(true, true, sel)) = event,
               sel == TestFixtures.receiverBoundary,
               ep == beforeState.epoch,
               beforeState.active?.id == id,
               beforeState.active?.isVerified == false,
               var a = inner.state.active,
               a.id == id,
               a.isVerified,
               a.monitoring,
               LedgerCaptureTable.isWireRunning(a.capture),
               a.rx > 0,
               inner.routedLinkID == nil
            {
                var st = inner.state
                a.phase = .receiving
                a.chosen = true
                a.sent &+= 1
                let seq = a.sent
                st.active = a
                stateOverride = st
                routedOverride = .some(id)
                effects.append(.route(from: nil, to: id))
                effects.append(.link(epoch: ep, id: id, .send(.health(seq: seq, ack: a.seen, rx: a.rx, selected: true, output: st.output == .running))))
            }
            return effects

        case .routeKeptAfterRevocation:
            // When active credential is revoked/changed while A is routed, keep the route & active link alive!
            if case let .credential(active: newRev) = event,
               !beforeState.asleep,
               let rID = beforeRoute,
               let prevActive = beforeState.active,
               prevActive.id == rID,
               newRev != prevActive.revision
            {
                _ = inner.step(event, nowMs: nowMs, newID: newID)
                var st = beforeState
                st.revision = newRev
                stateOverride = st
                routedOverride = .some(rID)
                return []
            }
            stateOverride = nil
            routedOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .healthSelectedBeforeRoute:
            // Swap `.route(from, to: id)` and `.send(.health(..., selected: true))` so health precedes route!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if let rIdx = effects.firstIndex(where: {
                if case .route(_, to: .some) = $0 { return true }
                return false
            }),
               case let .route(_, to: .some(routedID)) = effects[rIdx],
               let hIdx = effects.firstIndex(where: {
                   if case let .link(_, id, .send(.health(_, _, _, selected: true, _))) = $0, id == routedID {
                       return true
                   }
                   return false
               }),
               rIdx < hIdx
            {
                effects.swapAt(rIdx, hIdx)
            }
            return effects

        case .missingImmediateUnselectedHealth:
            // Drop immediate `health(selected: false)` when active A loses selection (e.g. pause->running or unverify)!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if beforeState.active?.chosen == true, inner.state.active?.chosen == false, let aID = beforeState.active?.id {
                effects.removeAll {
                    if case let .link(_, id, .send(.health(_, _, _, selected: false, _))) = $0, id == aID {
                        return true
                    }
                    return false
                }
            }
            return effects

        case .routeWithoutAudioWatchdog:
            // Drop `.audio` watchdog from both emitted effects and state.alarms when active A routes!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if let rID = inner.routedLinkID,
               let armIdx = effects.firstIndex(where: {
                   if case let .arm(_, a) = $0, a.kind == .audio, a.link == rID { return true }
                   return false
               })
            {
                if case let .arm(_, armed) = effects[armIdx] {
                    effects.remove(at: armIdx)
                    var st = inner.state
                    st.alarms.remove(armed)
                    stateOverride = st
                }
            }
            return effects

        case .misclassifiedPauseAsTerminal:
            // Planted capture misclassification: treat known pause `"recovering"` as terminal (closes link).
            stateOverride = nil
            routedOverride = nil
            if case let .link(ep, id, .control(.state(seq, ack, capture, muted, muteRev))) = event,
               capture == "recovering"
            {
                return inner.step(.link(epoch: ep, id: id, .control(.state(seq: seq, ack: ack, capture: "hardwareFailure", muted: muted, muteRev: muteRev))), nowMs: nowMs, newID: newID)
            }
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .misclassifiedTerminalAsPause:
            // Planted capture misclassification: treat terminal `"needsUserStart"` as known pause (keeps link alive).
            stateOverride = nil
            routedOverride = nil
            if case let .link(ep, id, .control(.state(seq, ack, capture, muted, muteRev))) = event,
               capture == "needsUserStart"
            {
                let effects = inner.step(.link(epoch: ep, id: id, .control(.state(seq: seq, ack: ack, capture: "starting", muted: muted, muteRev: muteRev))), nowMs: nowMs, newID: newID)
                var st = inner.state
                if st.active?.id == id { st.active?.capture = "needsUserStart" }
                if st.staged?.id == id { st.staged?.capture = "needsUserStart" }
                stateOverride = st
                return effects
            }
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .misclassifiedPauseAsRunning:
            // Planted capture misclassification: treat known pause `"interrupted"` as `"running"` (does not silence/pause).
            stateOverride = nil
            routedOverride = nil
            if case let .link(ep, id, .control(.state(seq, ack, capture, muted, muteRev))) = event,
               capture == "interrupted"
            {
                let effects = inner.step(.link(epoch: ep, id: id, .control(.state(seq: seq, ack: ack, capture: "running", muted: muted, muteRev: muteRev))), nowMs: nowMs, newID: newID)
                var st = inner.state
                if st.active?.id == id { st.active?.capture = "interrupted" }
                if st.staged?.id == id { st.staged?.capture = "interrupted" }
                stateOverride = st
                return effects
            }
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .missingRecheckBoundary:
            // Planted fault: drop .recheckBoundary on .pathChanged!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            effects.removeAll {
                if case .link(_, _, .recheckBoundary) = $0 { return true }
                return false
            }
            return effects

        case .idleBlackHoleMissingIgnored:
            // Planted fault: ignore .blackHolePresent(false) while idle (leave output == .stopped instead of .deviceMissing)!
            if case .blackHolePresent(false) = event,
               !beforeState.isShutdown,
               !beforeState.asleep,
               beforeState.active?.committed != true,
               beforeState.staged?.committed != true,
               beforeState.output != .running
            {
                let effects = inner.step(event, nowMs: nowMs, newID: newID)
                var st = inner.state
                st.output = .stopped
                stateOverride = st
                routedOverride = nil
                return effects
            }
            stateOverride = nil
            routedOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .idleBlackHoleArmsRetry:
            // Planted fault: arm .outputRetry when .blackHolePresent(false) arrives while idle!
            if case .blackHolePresent(false) = event,
               !beforeState.isShutdown,
               !beforeState.asleep,
               beforeState.active?.committed != true,
               beforeState.staged?.committed != true
            {
                var effects = inner.step(event, nowMs: nowMs, newID: newID)
                var st = inner.state
                let retryAlarm = Alarm(kind: .outputRetry, link: nil, token: st.nextToken, dueMs: nowMs + Timing.receiverOutputRetryDelayMs)
                st.nextToken &+= 1
                st.alarms.insert(retryAlarm)
                stateOverride = st
                routedOverride = nil
                effects.append(.arm(epoch: st.epoch, retryAlarm))
                return effects
            }
            stateOverride = nil
            routedOverride = nil
            return inner.step(event, nowMs: nowMs, newID: newID)

        case .postShutdownNotIgnored:
            // Planted fault: emit an effect after terminal shutdown!
            let effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if beforeState.isShutdown {
                return [.cancelPairing]
            }
            return effects

        case .duplicateCloseOnShutdown:
            // Planted fault: emit duplicate .link(.close) on .shutdown!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if case .shutdown = event, let closeEff = effects.first(where: { if case .link(_, _, .close) = $0 { return true }; return false }) {
                effects.append(closeEff)
            }
            return effects

        case .duplicateTicketReplyOnShutdown:
            // Planted fault: duplicate ticket refusal on .shutdown (or reply again to a committed ticket)!
            var effects = inner.step(event, nowMs: nowMs, newID: newID)
            stateOverride = nil
            routedOverride = nil
            if case .shutdown = event {
                if let repEff = effects.first(where: { if case .reply = $0 { return true }; return false }) {
                    effects.append(repEff)
                } else if let s = beforeState.staged, let t = s.ticket {
                    effects.append(.reply(id: s.id, ticket: t, .close))
                }
            }
            return effects
        }
    }
}

// MARK: - Mutation Suite Proving Independent Checkers & Strict Healthy Phases (>= 15 Planted Faults)

final class MachineMutationTests: XCTestCase {
    private static let senderShortSeeds = 2_000
    private static let receiverShortSeeds = 2_000
    private static let twoMachineShortSeeds = 100

    private func findFirstCatchOnSender(
        fault: SenderPlantedFault,
        checkInvariants: Bool = true
    ) -> (seed: UInt64, message: String)? {
        for idx in 0..<Self.senderShortSeeds {
            let seed = UInt64(1_000_000 + idx + 1)
            let steps = MachineExplorerTests.generateSenderSteps(seed: seed)
            if let failure = MachineExplorerTests.evaluateSenderSteps(
                steps,
                makeMachine: { MutatingSenderMachine(fault: fault) },
                checkInvariants: checkInvariants
            ) {
                return (seed, failure)
            }
        }
        return nil
    }

    private func findFirstCatchOnReceiver(
        fault: ReceiverPlantedFault,
        checkInvariants: Bool = true
    ) -> (seed: UInt64, message: String)? {
        for idx in 0..<Self.receiverShortSeeds {
            let seed = UInt64(2_000_000 + idx + 1)
            let steps = MachineExplorerTests.generateReceiverSteps(seed: seed)
            if let failure = MachineExplorerTests.evaluateReceiverSteps(
                steps,
                makeMachine: { MutatingReceiverMachine(fault: fault) },
                checkInvariants: checkInvariants
            ) {
                return (seed, failure)
            }
        }
        return nil
    }

    /// Runs ALL planted faults (13 Sender + 16 Receiver + 3 Two-Machine = 32) through the exact short explorer
    /// and asserts 100% catch rate within the normal short run!
    func testMutationSuite_AllPlantedFaultsCaughtWithinNormalShortRun() {
        var totalPlanted = 0
        var totalCaught = 0

        // 1. All Sender planted faults (short run <= 2,000 seeds).
        for fault in SenderPlantedFault.allCases {
            totalPlanted += 1
            if let caught = findFirstCatchOnSender(fault: fault, checkInvariants: true) {
                totalCaught += 1
                print("[MUTATION-CAUGHT] sender.\(fault.rawValue) seed=\(caught.seed) msg=\(caught.message.prefix(140))")
            } else {
                XCTFail("Planted Sender fault '\(fault.rawValue)' escaped the \(Self.senderShortSeeds)-seed short run!")
            }
        }

        // 2. All Receiver planted faults (short run <= 2,000 seeds).
        for fault in ReceiverPlantedFault.allCases {
            totalPlanted += 1
            if let caught = findFirstCatchOnReceiver(fault: fault, checkInvariants: true) {
                totalCaught += 1
                print("[MUTATION-CAUGHT] receiver.\(fault.rawValue) seed=\(caught.seed) msg=\(caught.message.prefix(140))")
            } else {
                XCTFail("Planted Receiver fault '\(fault.rawValue)' escaped the \(Self.receiverShortSeeds)-seed short run!")
            }
        }

        // 3. Two-Machine planted fault #1: Spurious Sender halt with a non-empty message (short run <= 100 seeds).
        totalPlanted += 1
        do {
            var caught: (UInt64, String)? = nil
            for idx in 0..<Self.twoMachineShortSeeds {
                let seed = UInt64(3_000_000 + idx + 1)
                let scenario = MachineExplorerTests.generateTwoMachineScenario(seed: seed)
                if let err = MachineExplorerTests.evaluateTwoMachineScenario(
                    scenario,
                    makeSender: { MutatingSenderMachine(fault: .spuriousHalt) },
                    makeReceiver: { ReceiverMachine() }
                ) {
                    caught = (seed, err)
                    break
                }
            }
            if let caught {
                totalCaught += 1
                print("[MUTATION-CAUGHT] twoMachine.spuriousHalt seed=\(caught.0) msg=\(caught.1.prefix(140))")
            } else {
                XCTFail("Planted Two-Machine fault 'spuriousHalt' escaped the \(Self.twoMachineShortSeeds)-seed short run!")
            }
        }

        // 4. Two-Machine planted fault #2: Broken playout (0 fresh audible markers after healing despite connected sessions).
        totalPlanted += 1
        do {
            var caught: (UInt64, String)? = nil
            for idx in 0..<Self.twoMachineShortSeeds {
                let seed = UInt64(3_000_000 + idx + 1)
                let scenario = MachineExplorerTests.generateTwoMachineScenario(seed: seed)
                if let err = MachineExplorerTests.evaluateTwoMachineScenario(
                    scenario,
                    makeSender: { SenderMachine() },
                    makeReceiver: { ReceiverMachine() },
                    configureSim: { sim in
                        sim.config.playout.dropAllPlayoutOutput = true
                    }
                ) {
                    caught = (seed, err)
                    break
                }
            }
            if let caught {
                totalCaught += 1
                print("[MUTATION-CAUGHT] twoMachine.noFreshAudibleMarkersAfterHeal seed=\(caught.0) msg=\(caught.1.prefix(140))")
            } else {
                XCTFail("Planted Two-Machine fault 'noFreshAudibleMarkersAfterHeal' escaped the \(Self.twoMachineShortSeeds)-seed short run!")
            }
        }

        // 5. Two-Machine planted fault #3: Pre-heal in-flight markers at 130 ms one-way delay exit
        //    playout after `healAtMs`, while zero frames captured strictly after `healAtMs` are played out.
        totalPlanted += 1
        do {
            let scenario = MachineExplorerTests.TwoMachineScenario(
                seed: 3_099_999,
                oneWayDelayMs: 130,
                jitterMs: 0,
                baseLossPercent: 0,
                chaosEndMs: 6_000,
                faults: []
            )
            let healAtMs = scenario.chaosEndMs + 5_000
            if let err = MachineExplorerTests.evaluateTwoMachineScenario(
                scenario,
                makeSender: { SenderMachine() },
                makeReceiver: { ReceiverMachine() },
                configureSim: { sim in
                    sim.config.playout.dropFramesCreatedAfterMs = healAtMs
                }
            ) {
                XCTAssertTrue(err.contains("freshAudibleOnRoute=0"), "Expected freshAudibleOnRoute=0, got: \(err)")
                totalCaught += 1
                print("[MUTATION-CAUGHT] twoMachine.onlyPreHealInFlightMarkersAt130ms seed=\(scenario.seed) msg=\(err.prefix(140))")
            } else {
                XCTFail("Planted Two-Machine fault 'onlyPreHealInFlightMarkersAt130ms' escaped post-heal playout check!")
            }
        }

        // 6. Two-Machine planted fault #4: dropping buffered applying-time `bye("revoked")`
        //    is caught by the applying-time two-machine simulation schedule even with invariant checks disabled!
        totalPlanted += 1
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = .channelOpenBeforeTransport(transportDelayMs: 1_500)
            config.senderApplySchedule = .concurrentWithICE(applyDelayMs: 900, outcome: .success)

            let sim = TwoMachineSimulatorBase(
                seed: 70_999,
                config: config,
                sender: MutatingSenderMachine(fault: .dropBufferedControlsOnApply),
                receiver: ReceiverMachine()
            )
            sim.enableMachineInvariantChecks = false
            sim.bootBoth()

            var revokedAtMs: UInt64? = nil
            var t: UInt64 = 0
            while t < 2_000 {
                t += 5
                sim.run(until: t)
                if let s = sim.sender.state.staged, s.phase == .applying, !s.committed, s.channel {
                    revokedAtMs = t
                    sim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            XCTAssertNotNil(revokedAtMs)
            sim.run(until: (revokedAtMs ?? 0) + 1_200)
            // Simulator independently counted the applying-time revocation as effective upon commit,
            // yet the broken Sender dropped the buffered bye and stayed wanted (failed to halt)!
            if sim.effectiveApplyingRevokedByeCount == 1
                && sim.deliveredAuthenticatedRevokedByeCount == 1
                && sim.sender.state.wanted
            {
                totalCaught += 1
                print("[MUTATION-CAUGHT] twoMachine.dropBufferedControlsOnApply seed=70999 msg=effectiveApplyingRevokedByeCount=1 but Sender remained wanted")
            } else {
                XCTFail("Planted two-machine fault 'dropBufferedControlsOnApply' escaped applying-time simulation check!")
            }
        }

        // 7. Two-Machine planted fault #5: discard ONLY buffered applying-time `.health`
        //    while RETAINING buffered `bye("revoked")`. Prove (a) revocation replay still halts, and
        //    (b) immediate post-apply inspection catches the missing health replay BEFORE any later report!
        totalPlanted += 1
        do {
            // (a) Verify buffered revocation IS retained by this mutation.
            var revConfig = NetworkConfig()
            revConfig.oneWayDelayMs = 25
            revConfig.jitterMs = 0
            revConfig.lossRate = 0.0
            revConfig.senderCallbackOrder = .channelOpenBeforeTransport(transportDelayMs: 1_500)
            revConfig.senderApplySchedule = .concurrentWithICE(applyDelayMs: 900, outcome: .success)

            let revSim = TwoMachineSimulatorBase(
                seed: 70_998,
                config: revConfig,
                sender: MutatingSenderMachine(fault: .dropBufferedHealthOnApply),
                receiver: ReceiverMachine()
            )
            revSim.enableMachineInvariantChecks = false
            revSim.bootBoth()
            var revAt: UInt64? = nil
            var rt: UInt64 = 0
            while rt < 2_000 {
                rt += 5
                revSim.run(until: rt)
                if let s = revSim.sender.state.staged, s.phase == .applying, !s.committed, s.channel {
                    revAt = rt
                    revSim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            XCTAssertNotNil(revAt)
            revSim.run(until: (revAt ?? 0) + 1_200)
            XCTAssertFalse(revSim.sender.state.wanted, "dropBufferedHealthOnApply must retain buffered bye(\"revoked\")")
            XCTAssertEqual(revSim.sender.terminalReason, .revokedByMac)

            // (b) Now run non-revoked applying-time scenario and check immediate post-apply snapshot!
            var healthConfig = NetworkConfig()
            healthConfig.oneWayDelayMs = 25
            healthConfig.jitterMs = 0
            healthConfig.lossRate = 0.0
            healthConfig.senderCallbackOrder = .transportBeforeChannelOpen
            healthConfig.senderApplySchedule = .concurrentWithICE(applyDelayMs: 700, outcome: .success)

            let hSim = TwoMachineSimulatorBase(
                seed: 70_997,
                config: healthConfig,
                sender: MutatingSenderMachine(fault: .dropBufferedHealthOnApply),
                receiver: ReceiverMachine()
            )
            hSim.enableMachineInvariantChecks = false
            hSim.bootBoth()
            var ht: UInt64 = 0
            while hSim.lastCommittedApplyingSnapshot == nil && ht < 3_000 {
                ht += 1
                hSim.run(until: ht)
            }
            if let lastEarly = hSim.observedApplyingHealthReceipts.last,
               let snap = hSim.lastCommittedApplyingSnapshot,
               lastEarly.seq >= 1,
               snap.seen != lastEarly.seq || snap.lastReport == nil
            {
                totalCaught += 1
                print("[MUTATION-CAUGHT] twoMachine.dropBufferedHealthOnApply seed=70997 msg=earlyHealthSeq=\(lastEarly.seq) but immediate post-apply seen=\(snap.seen) lastReport=\(String(describing: snap.lastReport))")
            } else {
                XCTFail("Planted two-machine fault 'dropBufferedHealthOnApply' escaped immediate post-apply health replay check!")
            }
        }

        XCTAssertGreaterThanOrEqual(totalPlanted, 15, "Mutation suite must test at least 15 planted faults")
        XCTAssertEqual(totalCaught, totalPlanted, "Every planted fault must be caught within the normal short run")
        print("[MUTATION-SUMMARY] caught=\(totalCaught)/\(totalPlanted)")
    }

    /// Independently proves that the healthy phase ALONE (even with per-step invariant checks disabled)
    /// catches missing `.open`, `.create`, `.negotiate`, `.answer`, and `.listen` because it answers
    /// outstanding emitted effects exclusively and never manufactures progress!
    func testMutationSuite_HealthyPhaseAloneCatchesMissingLifecycleEffects() {
        let senderHealthyFaults: [SenderPlantedFault] = [.missingOpen, .missingCreate, .missingNegotiate]
        for fault in senderHealthyFaults {
            var caught: (UInt64, String)? = nil
            for idx in 0..<Self.senderShortSeeds {
                let seed = UInt64(1_000_000 + idx + 1)
                let steps = MachineExplorerTests.generateSenderSteps(seed: seed)
                if let failure = MachineExplorerTests.evaluateSenderSteps(
                    steps,
                    makeMachine: { MutatingSenderMachine(fault: fault) },
                    checkInvariants: false
                ), failure.contains("did not recover") {
                    caught = (seed, failure)
                    break
                }
            }
            XCTAssertNotNil(caught, "Healthy phase alone must catch sender.\(fault.rawValue) as a recovery failure without inventing progress")
            if let caught {
                print("[HEALTHY-PHASE-CAUGHT] sender.\(fault.rawValue) seed=\(caught.0) msg=\(caught.1.prefix(120))")
            }
        }

        let receiverHealthyFaults: [ReceiverPlantedFault] = [.missingCreate, .missingAnswer, .missingListen]
        for fault in receiverHealthyFaults {
            var caught: (UInt64, String)? = nil
            for idx in 0..<Self.receiverShortSeeds {
                let seed = UInt64(2_000_000 + idx + 1)
                let steps = MachineExplorerTests.generateReceiverSteps(seed: seed)
                if let failure = MachineExplorerTests.evaluateReceiverSteps(
                    steps,
                    makeMachine: { MutatingReceiverMachine(fault: fault) },
                    checkInvariants: false
                ), failure.contains("did not route") {
                    caught = (seed, failure)
                    break
                }
            }
            XCTAssertNotNil(caught, "Healthy phase alone must catch receiver.\(fault.rawValue) as a routing failure without inventing progress")
            if let caught {
                print("[HEALTHY-PHASE-CAUGHT] receiver.\(fault.rawValue) seed=\(caught.0) msg=\(caught.1.prefix(120))")
            }
        }
    }

    /// Independently proves that `evaluateTwoMachineScenario`'s authorized-halt check ALONE (even with
    /// single-step invariant checks disabled) rejects a spurious halt on a scenario with no injected
    /// credential revocation or terminal capture!
    func testMutationSuite_TwoMachineAuthorizedHaltCheckAloneRejectsSpuriousHalt() {
        var caught: (UInt64, String)? = nil
        for idx in 0..<Self.twoMachineShortSeeds {
            let seed = UInt64(3_000_000 + idx + 1)
            let scenario = MachineExplorerTests.generateTwoMachineScenario(seed: seed)
            // Pick a scenario with NO authorized terminal cause injected (no revokeCredential, no terminalCapture).
            let hasAuthorizedTerminalFault = scenario.faults.contains { fault in
                switch fault.action {
                case .revokeCredential, .terminalCapture: return true
                default: return false
                }
            }
            guard !hasAuthorizedTerminalFault else { continue }
            if let err = MachineExplorerTests.evaluateTwoMachineScenario(
                scenario,
                makeSender: { MutatingSenderMachine(fault: .spuriousHalt) },
                makeReceiver: { ReceiverMachine() },
                configureSim: { sim in
                    sim.enableMachineInvariantChecks = false
                }
            ) {
                caught = (seed, err)
                break
            }
        }
        XCTAssertNotNil(caught, "Two-machine authorized-halt predicate alone must catch spurious halt")
        if let caught {
            XCTAssertTrue(caught.1.contains("Unauthorized or unexplained Sender halt"), "Got: \(caught.1)")
            XCTAssertTrue(caught.1.contains("Spurious path-change halt"), "Got: \(caught.1)")
            print("[TWOMACHINE-HALT-CAUGHT] seed=\(caught.0) msg=\(caught.1.prefix(140))")
        }
    }

    /// Exhaustively plants EVERY possible misclassification (2 wrong classes per case x 11 cases = 22 on Sender
    /// and 22 on Receiver = 44 planted misclassifications) and proves that the independent `LedgerCaptureTable`
    /// catches 100% of them without relying on product capture helpers!
    func testMutationSuite_ExhaustiveCaptureStateMisclassificationCaughtForEveryCase() {
        // Test-only wrapper that misclassifies ONE specific CaptureState as ONE wrong LedgerCaptureClass on Sender.
        struct SenderCaptureMisclassifier: InspectableSender {
            var inner = SenderMachine()
            let targetWireName: String
            let wrongClass: LedgerCaptureClass
            var armed: Bool = false
            private var stateOverride: MachineState? = nil

            init(targetWireName: String, wrongClass: LedgerCaptureClass) {
                self.targetWireName = targetWireName
                self.wrongClass = wrongClass
            }

            var state: MachineState { stateOverride ?? inner.state }
            var isSeeking: Bool { state.wanted && state.seekingSince != nil }
            var isConnected: Bool { state.wanted && state.active?.healthy == true }
            var connectionStatus: SenderConnectionStatus { inner.connectionStatus }
            var terminalReason: SenderTerminalReason? { inner.terminalReason }
            func isSending(at nowMs: UInt64) -> Bool { inner.isSending(at: nowMs) }

            mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
                if armed,
                   case let .capture(ep, cap) = event,
                   ep == inner.state.epoch,
                   inner.state.wanted,
                   LedgerCaptureTable.wireName(for: cap) == targetWireName
                {
                    let substitute: CaptureEvent
                    switch wrongClass {
                    case .running: substitute = .running
                    case .knownPause: substitute = .starting
                    case .terminal: substitute = .hardwareFailure(CaptureFailure(category: .hardwareError))
                    }
                    var effects = inner.step(.capture(ep, substitute), nowMs: nowMs, newID: newID)
                    var st = inner.state
                    st.capture = cap.sanitizedCaptureState
                    stateOverride = st
                    let trueWire = LedgerCaptureTable.wireName(for: cap)
                    for i in effects.indices {
                        if case let .link(lEp, id, .send(.state(seq, ack, _, muted, muteRev))) = effects[i] {
                            effects[i] = .link(epoch: lEp, id: id, .send(.state(seq: seq, ack: ack, capture: trueWire, muted: muted, muteRev: muteRev)))
                        }
                    }
                    return effects
                }
                stateOverride = nil
                return inner.step(event, nowMs: nowMs, newID: newID)
            }
        }

        // Test-only wrapper that misclassifies ONE specific wire capture name as ONE wrong LedgerCaptureClass on Receiver.
        struct ReceiverCaptureMisclassifier: InspectableReceiver {
            var inner = ReceiverMachine()
            let targetWireName: String
            let wrongClass: LedgerCaptureClass
            private var stateOverride: MachineState? = nil

            init(targetWireName: String, wrongClass: LedgerCaptureClass) {
                self.targetWireName = targetWireName
                self.wrongClass = wrongClass
            }

            var state: MachineState { stateOverride ?? inner.state }
            var routedLinkID: UUID? { inner.routedLinkID }
            var controlDelayedLinks: Set<UUID> { inner.controlDelayedLinks }
            var activeStallCause: ReceiverStallCause? { inner.activeStallCause }
            var pendingMuteRequest: ReceiverPendingMuteRequest? { inner.pendingMuteRequest }
            var lastMuteError: ReceiverMuteError? { inner.lastMuteError }
            var canRequestMute: Bool { inner.canRequestMute }

            mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
                if case let .link(ep, id, .control(.state(seq, ack, cap, muted, muteRev))) = event,
                   ep == inner.state.epoch,
                   !inner.state.asleep,
                   cap == targetWireName
                {
                    let substituteWire: String
                    switch wrongClass {
                    case .running: substituteWire = "running"
                    case .knownPause: substituteWire = "starting"
                    case .terminal: substituteWire = "hardwareFailure"
                    }
                    let effects = inner.step(.link(epoch: ep, id: id, .control(.state(seq: seq, ack: ack, capture: substituteWire, muted: muted, muteRev: muteRev))), nowMs: nowMs, newID: newID)
                    var st = inner.state
                    if st.active?.id == id { st.active?.capture = cap }
                    if st.staged?.id == id { st.staged?.capture = cap }
                    stateOverride = st
                    return effects
                }
                stateOverride = nil
                return inner.step(event, nowMs: nowMs, newID: newID)
            }
        }

        // Helper: drive a Sender to a healthy connected active A (either running or paused depending on case).
        func checkSenderMisclassification(state targetState: CaptureEvent, wrongClass: LedgerCaptureClass) -> String? {
            let uuids = DeterministicUUIDs()
            var sender = SenderCaptureMisclassifier(
                targetWireName: LedgerCaptureTable.wireName(for: targetState),
                wrongClass: wrongClass
            )
            var checker = SenderInvariantChecker()
            var now: UInt64 = 1_000
            func send(_ ev: Event, dt: UInt64 = 10) -> String? {
                now += dt
                let eff = sender.step(ev, nowMs: now, newID: uuids.next)
                return checker.check(event: ev, nowMs: now, after: sender, effects: eff)
            }
            if let v = send(.foreground(true), dt: 0) { return v }
            if let v = send(.credential(active: TestFixtures.revision1), dt: 0) { return v }
            if let v = send(.start(TestFixtures.peerID, revision: TestFixtures.revision1), dt: 0) { return v }
            let ep = sender.state.epoch
            if let v = send(.permission(ep, granted: true), dt: 0) { return v }
            if let v = send(.capture(ep, .running)) { return v }
            let linkID = sender.state.staged!.id
            if let v = send(.link(epoch: ep, id: linkID, .opened(.success(TestFixtures.boundary)))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .created(.success(())))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .prepared(.success(TestFixtures.offerSDP)))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .negotiated(.success(TestFixtures.answerSDP)))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .applied(.success(())))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .channelOpen)) { return v }
            let sSeq = sender.state.staged!.sent
            if let v = send(.link(epoch: ep, id: linkID, .control(.health(seq: 1, ack: sSeq, rx: 1, selected: true, output: true)))) { return v }

            // If testing misclassifying `.running`, first enter a clean pause (`.noInputAvailable`) so returning
            // to `.running` exercises the classification transition!
            if LedgerCaptureTable.classify(targetState) == .running {
                if let v = send(.capture(ep, .noInputAvailable)) { return v }
                let pauseSeq = sender.state.active!.sent
                if let v = send(.link(epoch: ep, id: linkID, .control(.health(seq: 2, ack: pauseSeq, rx: 1, selected: true, output: true)))) { return v }
            }

            // Arm the misclassification fault now and deliver the target capture state.
            sender.armed = true
            if let v = send(.capture(ep, targetState)) { return v }
            // Also send one follow-up health report with non-advancing rx in case the fault is running-vs-pause.
            if let act = sender.state.active {
                if let v = send(.link(epoch: ep, id: act.id, .control(.health(seq: act.seen + 1, ack: act.sent, rx: act.rx, selected: true, output: true)))) {
                    return v
                }
            }
            return nil
        }

        // Helper: drive a Receiver to a verified, routed active A (or paused A when testing `"running"`),
        // then deliver the target wire capture state and verify the independent ledger catches the misclassification!
        func checkReceiverMisclassification(state targetState: CaptureEvent, wrongClass: LedgerCaptureClass) -> String? {
            let uuids = DeterministicUUIDs()
            let targetWire = LedgerCaptureTable.wireName(for: targetState)
            var receiver = ReceiverCaptureMisclassifier(targetWireName: targetWire, wrongClass: wrongClass)
            var checker = ReceiverInvariantChecker()
            var now: UInt64 = 1_000
            func send(_ ev: Event, dt: UInt64 = 10) -> String? {
                now += dt
                let eff = receiver.step(ev, nowMs: now, newID: uuids.next)
                return checker.check(event: ev, nowMs: now, after: receiver, effects: eff)
            }
            if let v = send(.credential(active: TestFixtures.revision1), dt: 0) { return v }
            if let v = send(.boot(Timing.defaultPort), dt: 0) { return v }
            let lTok = receiver.state.listenerToken
            if let v = send(.listener(token: lTok, .listening(address: TestFixtures.receiverBoundary.localAddress, index: TestFixtures.receiverBoundary.localInterfaceIndex, port: Timing.defaultPort), invalidLinks: [])) { return v }
            let linkID = uuids.next()
            let ticket = uuids.next()
            let session = uuids.next()
            if let v = send(.offer(id: linkID, ticket: ticket, peer: TestFixtures.peerID, revision: TestFixtures.revision1, session: session, boundary: TestFixtures.receiverBoundary, sdp: TestFixtures.offerSDP)) { return v }
            let ep = receiver.state.epoch
            if let v = send(.link(epoch: ep, id: linkID, .created(.success(())))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .answerReady(ticket: ticket, revision: TestFixtures.revision1, .success(TestFixtures.answerSDP)))) { return v }
            let outTok = receiver.state.outputToken
            if let v = send(.output(token: outTok, .running)) { return v }
            if let v = send(.replied(id: linkID, ticket: ticket, .success(()))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.receiverBoundary))) { return v }
            if let v = send(.link(epoch: ep, id: linkID, .channelOpen)) { return v }

            // Establish initial state: for testing `"running"` misclassification, start from paused `"noInputAvailable"`;
            // for all other cases (known pauses & terminals), start from routed `"running"`.
            var seq: UInt64 = 1
            if LedgerCaptureTable.classify(targetState) == .running {
                let hSeq = receiver.state.staged?.sent ?? 0
                if let v = send(.link(epoch: ep, id: linkID, .control(.state(seq: seq, ack: hSeq, capture: "noInputAvailable", muted: false, muteRev: 0)))) { return v }
                seq += 1
            } else {
                let hSeq = receiver.state.staged?.sent ?? 0
                if let v = send(.link(epoch: ep, id: linkID, .control(.state(seq: seq, ack: hSeq, capture: "running", muted: false, muteRev: 0)))) { return v }
                seq += 1
                if let v = send(.link(epoch: ep, id: linkID, .packets(1))) { return v }
            }

            let hSeqNow = receiver.state.active?.sent ?? receiver.state.staged?.sent ?? 0
            if let v = send(.link(epoch: ep, id: linkID, .control(.state(seq: seq, ack: hSeqNow, capture: targetWire, muted: false, muteRev: 0)))) { return v }
            return nil
        }

        let allClasses: [LedgerCaptureClass] = [.running, .knownPause, .terminal]
        var totalChecked = 0
        var totalCaught = 0

        for capState in LedgerCaptureTable.allCasesForTesting {
            let trueClass = LedgerCaptureTable.classify(capState)
            let wire = LedgerCaptureTable.wireName(for: capState)
            XCTAssertEqual(LedgerCaptureTable.classifyWire(wire), trueClass, "Wire table must agree with CaptureState table for \(wire)")

            for wrongClass in allClasses where wrongClass != trueClass {
                totalChecked += 1
                if let err = checkSenderMisclassification(state: capState, wrongClass: wrongClass) {
                    totalCaught += 1
                    _ = err
                } else {
                    XCTFail("Sender independent ledger failed to catch misclassification of '\(wire)' (\(trueClass) -> \(wrongClass))")
                }

                totalChecked += 1
                if let err = checkReceiverMisclassification(state: capState, wrongClass: wrongClass) {
                    totalCaught += 1
                    _ = err
                } else {
                    XCTFail("Receiver independent ledger failed to catch misclassification of '\(wire)' (\(trueClass) -> \(wrongClass))")
                }
            }
        }

        XCTAssertEqual(totalChecked, 44, "11 capture states x 2 wrong classes x 2 machines = 44")
        XCTAssertEqual(totalCaught, totalChecked, "Every planted capture misclassification must be caught")
        print("[CAPTURE-TABLE-MUTATION] caught=\(totalCaught)/\(totalChecked) across all 11 capture states")
    }
}
