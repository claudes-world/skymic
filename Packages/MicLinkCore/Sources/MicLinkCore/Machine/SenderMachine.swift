// SPDX-License-Identifier: MIT

import Foundation

/// High-level connection phase derived from `SenderMachine.state`
public enum SenderConnectionStatus: Equatable, Sendable {
    case stopped
    case waitingForPermission
    case waitingForActivation
    case connecting
    case verifying
    case recovering
    case connected

    /// User-facing status text.
    public var displayText: String {
        switch self {
        case .stopped:
            "Stopped"
        case .waitingForPermission:
            "Waiting for microphone permission"
        case .waitingForActivation:
            "Open SkyMic to start the microphone"
        case .connecting:
            "Connecting"
        case .verifying:
            "Verifying"
        case .recovering:
            "Recovering"
        case .connected:
            "Connected"
        }
    }
}

/// Structured reason why the most recent `SenderMachine` run ended.
///
/// `nil` before any run starts and whenever `state.wanted == true`. Set on every halt
/// (`wanted: true -> false`) and cleared when a subsequent `.start` is accepted, so apps project
/// terminal banners without matching `state.message` text.
public enum SenderTerminalReason: Equatable, Sendable {
    public enum Failure: Equatable, Sendable {
        case hardwareFailure(CaptureFailure)
        case captureStoppedUnexpectedly
        case captureStartFailed(CaptureFailure)
        case localBoundaryViolation

        /// Fixed user-facing message for this terminal failure (never interpolates external text).
        public var displayText: String {
            switch self {
            case let .hardwareFailure(failure):
                failure.displayText
            case .captureStoppedUnexpectedly:
                "Capture stopped unexpectedly"
            case let .captureStartFailed(failure):
                failure.displayText
            case .localBoundaryViolation:
                "Network boundary violation detected"
            }
        }

        /// Sanitized diagnostic string containing only finite category names and optional
        /// allowlisted `(domain, code)` error details.
        public var diagnosticSummary: String {
            switch self {
            case let .hardwareFailure(failure):
                "hardware_failure:\(failure.diagnosticSummary)"
            case .captureStoppedUnexpectedly:
                "capture_stopped_unexpectedly"
            case let .captureStartFailed(failure):
                "capture_start_failed:\(failure.diagnosticSummary)"
            case .localBoundaryViolation:
                "local_boundary_violation"
            }
        }
    }

    case userStopped
    case revokedByMac
    case repeatedlyRefused
    case permissionDenied
    case credentialRemoved
    case credentialChanged
    case needsUserStart
    case failure(Failure)

    /// Sanitized diagnostic identifier for this terminal reason (never free-form text).
    public var diagnosticSummary: String {
        switch self {
        case .userStopped: "user_stopped"
        case .revokedByMac: "revoked_by_mac"
        case .repeatedlyRefused: "repeatedly_refused"
        case .permissionDenied: "permission_denied"
        case .credentialRemoved: "credential_removed"
        case .credentialChanged: "credential_changed"
        case .needsUserStart: "needs_user_start"
        case let .failure(failure): failure.diagnosticSummary
        }
    }
}

/// Pure state machine for the iPad/iPhone sender.
///
/// No clock, no tasks, no networking, no disk/log I/O. Every duration uses `Timing`.
public struct SenderMachine: Machine, Equatable, Sendable {
    public private(set) var state: MachineState
    /// Structured terminal reason for the most recent halt (`nil` before first run or while `state.wanted == true`).
    public private(set) var terminalReason: SenderTerminalReason? = nil
    /// Refusal attempt IDs and monotonic timestamps (`ms`) preserved from the most recent
    /// `.repeatedlyRefused` halt (`[:]` before halt, after non-refusal halts, or once a new run starts).
    /// `state.refusals` itself is still cleared on halt invariants.
    public private(set) var lastHaltRefusals: [UUID: UInt64] = [:]

    /// Monotonic span (`ms`) between earliest and latest preserved refusal in `lastHaltRefusals`.
    public var lastHaltRefusalSpanMs: UInt64 {
        guard let earliest = lastHaltRefusals.values.min(),
              let latest = lastHaltRefusals.values.max()
        else { return 0 }
        return latest &- earliest
    }

    private static let waitingForPermissionMessage = "Waiting for microphone permission"
    private static let waitingForActivationMessage = "Open SkyMic to start the microphone"

    /// `sending` indicator freshness window (1.5 s), distinct from the
    /// 3-second recovery watchdogs (`Timing.senderAudioDeadlineMs` / `Timing.senderReportDeadlineMs`).
    public static let sendingIndicatorMaxAudioAgeMs: UInt64 = Timing.senderSendingIndicatorMaxAudioAgeMs

    private var hasBegunSeeking: Bool = false
    private var lastStepNowMs: UInt64 = 0
    private var ungatedLinks: Set<UUID> = []
    private var linksWithICE: Set<UUID> = []
    private var lastEchoableSeq: [UUID: UInt64] = [:]
    private var lastMuteRequestID: [UUID: UInt64] = [:]
    private var bufferedControls: [UUID: [Control]] = [:]

    public init(state: MachineState = MachineState()) {
        self.state = state
    }

    // MARK: - Derived Indicators

    public var isAppActive: Bool {
        state.foreground
    }

    public var isSeeking: Bool {
        state.wanted && state.seekingSince != nil
    }

    public var isConnected: Bool {
        state.wanted && state.active?.healthy == true
    }

    /// `sending` indicator evaluated at the latest stepped monotonic time.
    public var isSending: Bool {
        isSending(at: lastStepNowMs)
    }

    /// Section 6 `sending` indicator evaluated at `nowMs`: wanted, capture running, link connected,
    /// selected and boundary verified, not muted, Mac reporting received packets advancing within
    /// 1.5 seconds, and Mac output available.
    public func isSending(at nowMs: UInt64) -> Bool {
        guard state.wanted,
              state.capture == .running,
              !state.muted,
              let active = state.active,
              active.healthy,
              active.isVerified,
              active.chosen,
              active.output,
              let lastAudio = active.lastAudio,
              nowMs >= lastAudio,
              (nowMs - lastAudio) <= Timing.senderSendingIndicatorMaxAudioAgeMs
        else {
            return false
        }
        return true
    }

    /// Section 7 display status: waiting for microphone permission, waiting for app activation,
    /// connecting before first success, recovering thereafter when seeking, verifying while awaiting
    /// first proof, connected only when healthy.
    public var connectionStatus: SenderConnectionStatus {
        guard state.wanted else { return .stopped }
        if !state.captureStarted {
            if state.permission == .pending {
                return .waitingForPermission
            }
            if state.permission == .granted && !state.foreground {
                return .waitingForActivation
            }
        }
        if state.active?.healthy == true {
            return .connected
        }
        if state.staged?.phase == .verifying {
            return .verifying
        }
        return state.everConnected ? .recovering : .connecting
    }

    /// User-facing status text matching `connectionStatus`.
    public var statusText: String {
        connectionStatus.displayText
    }

    // MARK: - Machine Protocol

    public mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
        guard !state.isShutdown else { return [] }
        lastStepNowMs = max(lastStepNowMs, nowMs)
        var effects: [Effect] = []

        switch event {
        case .shutdown:
            handleShutdown(into: &effects)

        case let .start(peer, revision):
            handleStart(peer: peer, revision: revision, into: &effects)

        case .stop:
            if state.wanted {
                halt(
                    reason: nil,
                    terminalReason: .userStopped,
                    byeReason: "stop",
                    resetCaptureToOff: true,
                    into: &effects
                )
            }

        case let .mute(newMuted):
            handleMute(newMuted, nowMs: nowMs, into: &effects)

        case let .publishStateSnapshot(eventEpoch, linkID):
            handlePublishStateSnapshot(epoch: eventEpoch, linkID: linkID, nowMs: nowMs, into: &effects)

        case let .settings(newSettings):
            handleSettings(newSettings, into: &effects)

        case let .foreground(isForeground):
            handleForeground(isForeground, nowMs: nowMs, newID: newID, into: &effects)

        case let .permission(eventEpoch, granted):
            handlePermission(epoch: eventEpoch, granted: granted, into: &effects)

        case .pathChanged:
            handlePathChanged(nowMs: nowMs, newID: newID, into: &effects)

        case let .capture(eventEpoch, captureEvent):
            handleCapture(epoch: eventEpoch, captureEvent: captureEvent, nowMs: nowMs, newID: newID, into: &effects)

        case let .startFailed(eventEpoch, failure):
            guard eventEpoch == state.epoch, state.wanted, state.captureStarted else { return [] }
            halt(
                reason: failure.displayText,
                terminalReason: .failure(.captureStartFailed(failure)),
                byeReason: "close",
                resetCaptureToOff: true,
                into: &effects
            )

        case let .credential(active: newRevision):
            handleCredential(newRevision, into: &effects)

        case let .storeFailed(message):
            state.message = message
            effects.append(.notify(message))

        case let .link(eventEpoch, id, linkEvent):
            handleLinkEvent(epoch: eventEpoch, id: id, linkEvent: linkEvent, nowMs: nowMs, newID: newID, into: &effects)

        case let .fired(eventEpoch, alarm):
            handleFired(epoch: eventEpoch, alarm: alarm, nowMs: nowMs, newID: newID, into: &effects)

        // Receiver-only events are ignored on Sender.
        case .boot, .sleep, .wake, .pairing, .listenerFailed,
             .offer, .cancelled, .replied, .listener, .output, .deviceReturned, .blackHolePresent, .requestMute:
            break
        }

        return effects
    }

    // MARK: - Start / Halt / Credential

    private mutating func handleStart(
        peer: DeviceID,
        revision: UUID,
        into effects: inout [Effect]
    ) {
        // Ignore repeated Start while wanted.
        guard !state.wanted else { return }

        guard state.foreground else {
            let msg = "Open the app in the foreground to start sending"
            state.message = msg
            effects.append(.notify(msg))
            return
        }

        guard let activeRevision = state.revision, activeRevision == revision else {
            let msg = "Pair with a Mac before starting"
            state.message = msg
            effects.append(.notify(msg))
            return
        }

        state.epoch &+= 1
        state.wanted = true
        state.permission = .pending
        state.captureStarted = false
        state.peer = peer
        state.revision = revision
        state.capture = .off
        state.everConnected = false
        state.seekingSince = nil
        state.advisoryRetry = false
        state.refusals.removeAll()
        state.message = Self.waitingForPermissionMessage
        terminalReason = nil
        lastHaltRefusals.removeAll()
        hasBegunSeeking = false

        effects.append(.requestPermission(state.epoch))
    }

    private mutating func clearWaitingMessageIfPresent() {
        if state.message == Self.waitingForPermissionMessage
            || state.message == Self.waitingForActivationMessage
        {
            state.message = nil
        }
    }

    private mutating func handlePermission(
        epoch eventEpoch: UInt64,
        granted: Bool,
        into effects: inout [Effect]
    ) {
        guard eventEpoch == state.epoch, state.wanted, state.permission == .pending else { return }

        if granted {
            state.permission = .granted
            if state.foreground && !state.captureStarted {
                clearWaitingMessageIfPresent()
                state.captureStarted = true
                effects.append(.start(state.epoch, state.captureSettings, muted: state.muted))
            } else if !state.captureStarted {
                state.message = Self.waitingForActivationMessage
            }
        } else {
            state.permission = .denied
            state.capture = .permissionDenied
            halt(
                reason: CaptureState.permissionDenied.haltReason,
                terminalReason: .permissionDenied,
                byeReason: "close",
                resetCaptureToOff: false,
                resetPermissionTo: .denied,
                into: &effects
            )
        }
    }

    private mutating func handleShutdown(into effects: inout [Effect]) {
        guard !state.isShutdown else { return }
        if state.wanted {
            halt(
                reason: nil,
                terminalReason: .userStopped,
                byeReason: "stop",
                resetCaptureToOff: true,
                into: &effects
            )
        } else {
            state.captureStarted = false
            state.permission = .undetermined
            state.epoch &+= 1
        }
        state.isShutdown = true
    }

    private mutating func handleCredential(_ newRevision: UUID?, into effects: inout [Effect]) {
        let oldRevision = state.revision
        state.revision = newRevision

        guard state.wanted, newRevision != oldRevision else { return }
        let reason = newRevision == nil ? "Pairing removed" : "Pairing changed"
        let termReason: SenderTerminalReason = newRevision == nil ? .credentialRemoved : .credentialChanged
        halt(
            reason: reason,
            terminalReason: termReason,
            byeReason: "close",
            resetCaptureToOff: true,
            into: &effects
        )
    }

    private mutating func halt(
        reason: String?,
        terminalReason newTerminalReason: SenderTerminalReason,
        byeReason: String,
        skipByeForLink: UUID? = nil,
        resetCaptureToOff: Bool,
        resetPermissionTo: CapturePermission = .undetermined,
        into effects: inout [Effect]
    ) {
        let oldEpoch = state.epoch
        state.wanted = false
        state.captureStarted = false
        state.permission = resetPermissionTo
        self.terminalReason = newTerminalReason
        if newTerminalReason == .repeatedlyRefused {
            self.lastHaltRefusals = state.refusals
        } else {
            self.lastHaltRefusals.removeAll()
        }

        // Close gates and both links deterministically (active then staged) under the old epoch first.
        if let active = state.active {
            let linkBye: String? = (active.id == skipByeForLink) ? nil : byeReason
            closeLinkResources(active, epoch: oldEpoch, byeReason: linkBye, into: &effects)
            state.active = nil
        }
        if let staged = state.staged {
            let linkBye: String? = (staged.id == skipByeForLink) ? nil : byeReason
            closeLinkResources(staged, epoch: oldEpoch, byeReason: linkBye, into: &effects)
            state.staged = nil
        }

        // Stop old capture (or cancel pending permission request) under the old epoch.
        effects.append(.stop(oldEpoch))

        // Cancel all remaining run timers under the old epoch (no retry).
        state.cancelAllAlarms(epoch: oldEpoch, into: &effects)

        // Clear telemetry and history; retain muted, captureSettings, foreground, and revision.
        state.seekingSince = nil
        state.everConnected = false
        state.advisoryRetry = false
        state.refusals.removeAll()
        state.peer = nil
        hasBegunSeeking = false
        if resetCaptureToOff {
            state.capture = .off
        }

        ungatedLinks.removeAll()
        linksWithICE.removeAll()
        lastEchoableSeq.removeAll()
        lastMuteRequestID.removeAll()
        bufferedControls.removeAll()

        state.message = reason
        if let reason {
            effects.append(.notify(reason))
        }

        // Advance epoch after issuing all old-epoch cleanup effects.
        state.epoch &+= 1
    }

    // MARK: - Capture / Mute / Foreground / Path

    private mutating func handleCapture(
        epoch eventEpoch: UInt64,
        captureEvent newEvent: CaptureEvent,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard eventEpoch == state.epoch, state.wanted, state.captureStarted else { return }

        let newCapture = newEvent.sanitizedCaptureState
        if newEvent.isTerminalForSender {
            state.capture = newCapture
            let perm: CapturePermission = (newEvent == .permissionDenied) ? .denied : .undetermined
            let termReason: SenderTerminalReason
            switch newEvent {
            case .permissionDenied:
                termReason = .permissionDenied
            case .needsUserStart:
                termReason = .needsUserStart
            case let .hardwareFailure(failure):
                termReason = .failure(.hardwareFailure(failure))
            case .off:
                termReason = .failure(.captureStoppedUnexpectedly)
            default:
                termReason = .failure(.captureStoppedUnexpectedly)
            }
            halt(
                reason: newEvent.haltReason,
                terminalReason: termReason,
                byeReason: "close",
                resetCaptureToOff: false,
                resetPermissionTo: perm,
                into: &effects
            )
            return
        }

        let oldCapture = state.capture
        // Store first.
        state.capture = newCapture

        // Unchanged state never resets a timer.
        if oldCapture == newCapture {
            return
        }

        if newCapture == .running {
            if !hasBegunSeeking {
                hasBegunSeeking = true
                state.seekingSince = nowMs
                seekNow(nowMs: nowMs, newID: newID, into: &effects)
                return
            }

            // Returning from a known pause to running.
            if oldCapture != .running {
                onCaptureReturnedToRunning(nowMs: nowMs, into: &effects)
            }
            return
        }

        // Known pause (.starting, .interrupted, .noInputAvailable, .microphoneCoveredOrMuted, .needsForeground).
        if oldCapture == .running {
            onCaptureEnteredPause(nowMs: nowMs, into: &effects)
        } else if oldCapture.wireName != newCapture.wireName {
            // Transition between distinct known pauses: keep report deadlines, publish changed snapshot.
            publishSnapshotToOpenLinks(nowMs: nowMs, updateProofFloor: false, into: &effects)
        }
    }

    private mutating func onCaptureEnteredPause(nowMs: UInt64, into effects: inout [Effect]) {
        for isActive in [true, false] {
            guard var slot = (isActive ? state.active : state.staged) else { continue }
            state.cancel(kind: .audio, link: slot.id, into: &effects)
            slot.lastAudio = nil
            slot.baseline = slot.rx
            if isActive && slot.healthy {
                slot.phase = .paused
            }
            if slot.channel && slot.committed && slot.monitoring {
                sendStateSnapshot(on: &slot, nowMs: nowMs, updateProofFloor: true, into: &effects)
            }
            if isActive {
                state.active = slot
            } else {
                state.staged = slot
            }
        }
    }

    private mutating func onCaptureReturnedToRunning(nowMs: UInt64, into effects: inout [Effect]) {
        for isActive in [true, false] {
            guard var slot = (isActive ? state.active : state.staged) else { continue }
            slot.baseline = slot.rx
            slot.lastAudio = nil
            if isActive && slot.healthy {
                slot.phase = .verifying
            }
            if slot.monitoring {
                state.arm(
                    kind: .audio,
                    link: slot.id,
                    delayMs: Timing.senderAudioDeadlineMs,
                    nowMs: nowMs,
                    into: &effects
                )
            }
            if slot.channel && slot.committed && slot.monitoring {
                sendStateSnapshot(on: &slot, nowMs: nowMs, updateProofFloor: true, into: &effects)
            }
            if isActive {
                state.active = slot
            } else {
                state.staged = slot
            }
        }
    }

    private mutating func handleMute(_ newMuted: Bool, nowMs: UInt64, into effects: inout [Effect]) {
        let changed = (state.muted != newMuted)
        state.muted = newMuted
        // raise sender-owned mute revision on every accepted mute action (including no-op)
        // and immediately publish the updated state on open links.
        state.muteRevision &+= 1
        guard state.wanted, state.captureStarted else { return }

        if changed {
            effects.append(.mute(state.epoch, newMuted))
        }
        publishSnapshotToOpenLinks(nowMs: nowMs, updateProofFloor: false, into: &effects)
    }

    /// Publishes the current authoritative `state` snapshot on `linkID` without changing `muted`
    /// or advancing `muteRevision`.
    private mutating func handlePublishStateSnapshot(
        epoch eventEpoch: UInt64,
        linkID: UUID,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard eventEpoch == state.epoch,
              state.wanted,
              state.captureStarted,
              var active = state.active,
              active.id == linkID,
              active.revision == state.revision,
              active.channel && active.committed && active.monitoring
        else {
            return
        }
        sendStateSnapshot(on: &active, nowMs: nowMs, updateProofFloor: false, into: &effects)
        state.active = active
    }

    private mutating func handleSettings(_ newSettings: CaptureSettings, into effects: inout [Effect]) {
        let changed = (state.captureSettings != newSettings)
        state.captureSettings = newSettings
        guard changed, state.wanted, state.captureStarted else { return }

        effects.append(.applySettings(state.epoch, newSettings))
    }

    private mutating func handleForeground(
        _ isForeground: Bool,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        // Store app activity changes even when stopped.
        state.foreground = isForeground
        guard isForeground, state.wanted else { return }

        if !state.captureStarted {
            switch state.permission {
            case .pending:
                // Reconcile an open permission request on activation without showing a second prompt (same epoch).
                effects.append(.checkPermissionStatus(state.epoch))
            case .granted:
                clearWaitingMessageIfPresent()
                state.captureStarted = true
                effects.append(.start(state.epoch, state.captureSettings, muted: state.muted))
            case .undetermined, .denied:
                break
            }
            return
        }

        if state.capture == .needsForeground {
            effects.append(.retryCapture(state.epoch))
        }

        // Expedite ordinary pending retry immediately; preserve advisory delay.
        expediteOrdinaryRetryIfSeeking(nowMs: nowMs, newID: newID, into: &effects)
    }

    private func hasCreatedPeer(_ slot: Slot) -> Bool {
        slot.phase != .opening && slot.phase != .creating
    }

    private mutating func handlePathChanged(
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard state.wanted else { return }

        // Path uncertainty invalidates stored selected-pair evidence immediately so affected links
        // gate off until fresh positive transport evidence arrives. Existing watchdogs stay intact.
        if var active = state.active {
            active.selected = nil
            state.active = active
            revalidateLink(id: active.id, nowMs: nowMs, newID: newID, into: &effects)
            guard state.wanted else { return }
        }
        if var staged = state.staged {
            staged.selected = nil
            state.staged = staged
            revalidateLink(id: staged.id, nowMs: nowMs, newID: newID, into: &effects)
            guard state.wanted else { return }
        }

        // Emit link-scoped recheckBoundary ONLY for surviving links whose RTC peer has been created.
        if let active = state.active, hasCreatedPeer(active) {
            effects.append(.link(epoch: state.epoch, id: active.id, .recheckBoundary))
        }
        if let staged = state.staged, hasCreatedPeer(staged) {
            effects.append(.link(epoch: state.epoch, id: staged.id, .recheckBoundary))
        }

        // Expedite ordinary pending retry immediately; preserve advisory delay.
        expediteOrdinaryRetryIfSeeking(nowMs: nowMs, newID: newID, into: &effects)
    }

    private mutating func expediteOrdinaryRetryIfSeeking(
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard isSeeking,
              state.staged == nil,
              !state.advisoryRetry,
              state.hasAlarm(kind: .retry, link: nil)
        else {
            return
        }
        seekNow(nowMs: nowMs, newID: newID, into: &effects)
    }

    // MARK: - Seeking & Attempt Lifecycle

    private mutating func seekNow(
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard state.wanted,
              hasBegunSeeking,
              state.staged == nil,
              let peer = state.peer,
              let revision = state.revision
        else {
            return
        }

        state.cancel(kind: .retry, link: nil, into: &effects)
        state.advisoryRetry = false
        if state.seekingSince == nil {
            state.seekingSince = nowMs
        }

        let linkID = newID()
        let sessionID = newID()
        state.staged = Slot(
            id: linkID,
            session: sessionID,
            revision: revision,
            peer: peer,
            phase: .opening
        )

        effects.append(.link(epoch: state.epoch, id: linkID, .open(device: peer, revision: revision)))
        state.arm(
            kind: .open,
            link: linkID,
            delayMs: Timing.senderOpenTimeoutMs,
            nowMs: nowMs,
            into: &effects
        )
    }

    // MARK: - Link Events

    private mutating func handleLinkEvent(
        epoch eventEpoch: UInt64,
        id: UUID,
        linkEvent: LinkEvent,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard eventEpoch == state.epoch, state.wanted else { return }
        guard state.active?.id == id || state.staged?.id == id else { return }

        switch linkEvent {
        case let .opened(result):
            handleOpened(id: id, result: result, nowMs: nowMs, into: &effects)

        case let .created(result):
            handleCreated(id: id, result: result, nowMs: nowMs, into: &effects)

        case let .prepared(result):
            handlePrepared(id: id, result: result, nowMs: nowMs, into: &effects)

        case let .negotiated(result):
            handleNegotiated(id: id, result: result, nowMs: nowMs, into: &effects)

        case let .applied(result):
            handleApplied(id: id, result: result, nowMs: nowMs, newID: newID, into: &effects)

        case let .transport(iceConnected, dtlsConnected, selected):
            handleTransport(
                id: id,
                iceConnected: iceConnected,
                dtlsConnected: dtlsConnected,
                selected: selected,
                nowMs: nowMs,
                newID: newID,
                into: &effects
            )

        case .channelOpen:
            handleChannelOpen(id: id, nowMs: nowMs, into: &effects)

        case let .control(control):
            handleControl(id: id, control: control, nowMs: nowMs, newID: newID, into: &effects)

        case let .closed(failure):
            handleClosed(id: id, failure: failure, nowMs: nowMs, newID: newID, into: &effects)

        // Receiver-only link events are ignored on Sender.
        case .answerReady, .packets:
            break
        }
    }

    private mutating func handleOpened(
        id: UUID,
        result: Result<LinkBoundary, SignalFailure>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard var staged = state.staged, staged.id == id, staged.phase == .opening else { return }

        switch result {
        case let .success(boundary):
            state.cancel(kind: .open, link: id, into: &effects)
            staged.boundary = boundary
            staged.phase = .creating
            state.staged = staged
            state.arm(
                kind: .negotiation,
                link: id,
                delayMs: Timing.senderNegotiationTimeoutMs,
                nowMs: nowMs,
                into: &effects
            )
            effects.append(.link(epoch: state.epoch, id: id, .create(boundary)))

        case let .failure(failure):
            handleStagedFailure(failure, nowMs: nowMs, sendBye: false, into: &effects)
        }
    }

    private mutating func handleCreated(
        id: UUID,
        result: Result<Void, SignalFailure>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard var staged = state.staged, staged.id == id, staged.phase == .creating else { return }

        switch result {
        case .success:
            staged.phase = .preparing
            state.staged = staged
            effects.append(.link(epoch: state.epoch, id: id, .prepare))

        case let .failure(failure):
            handleStagedFailure(failure, nowMs: nowMs, sendBye: false, into: &effects)
        }
    }

    private mutating func handlePrepared(
        id: UUID,
        result: Result<Data, SignalFailure>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard var staged = state.staged, staged.id == id, staged.phase == .preparing else { return }

        switch result {
        case let .success(offerSDP):
            guard isValidSDP(offerSDP) else {
                handleStagedFailure(.malformed, nowMs: nowMs, sendBye: false, into: &effects)
                return
            }
            staged.offer = offerSDP
            staged.phase = .negotiating
            state.staged = staged
            effects.append(.link(epoch: state.epoch, id: id, .negotiate(session: staged.session, offer: offerSDP)))

        case let .failure(failure):
            handleStagedFailure(failure, nowMs: nowMs, sendBye: false, into: &effects)
        }
    }

    private mutating func handleNegotiated(
        id: UUID,
        result: Result<Data, SignalFailure>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard var staged = state.staged, staged.id == id, staged.phase == .negotiating else { return }

        switch result {
        case let .success(answerSDP):
            guard isValidSDP(answerSDP) else {
                handleStagedFailure(.malformed, nowMs: nowMs, sendBye: false, into: &effects)
                return
            }
            // Authenticated Answer clears advisory history.
            state.refusals.removeAll()
            state.advisoryRetry = false
            staged.phase = .applying
            state.staged = staged
            effects.append(.link(epoch: state.epoch, id: id, .applyAnswer(answerSDP)))

        case let .failure(failure):
            handleStagedFailure(failure, nowMs: nowMs, sendBye: false, into: &effects)
        }
    }

    private mutating func handleApplied(
        id: UUID,
        result: Result<Void, SignalFailure>,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard var staged = state.staged, staged.id == id, staged.phase == .applying else { return }

        switch result {
        case .success:
            state.cancel(kind: .negotiation, link: id, into: &effects)
            staged.committed = true
            staged.phase = .verifying
            state.staged = staged

            // Evaluate saved transport evidence before arming verification or replaying buffered controls.
            if staged.hasBoundaryMismatch {
                bufferedControls.removeValue(forKey: id)
                handleBoundaryMismatch(for: staged, isActive: false, nowMs: nowMs, newID: newID, into: &effects)
                return
            }

            // Replay ordered post-.channelOpen callbacks buffered during local answer application
            // against the actual sent sequence (0) BEFORE arming .verify, opening the gate, or starting monitoring.
            // A buffered bye("revoked") halts immediately without ever emitting .gate(true).
            let pending = bufferedControls.removeValue(forKey: id) ?? []
            for control in pending {
                guard state.wanted, state.staged?.id == id else { return }
                handleControl(id: id, control: control, nowMs: nowMs, newID: newID, into: &effects)
            }
            guard state.wanted, var currentStaged = state.staged, currentStaged.id == id else { return }

            state.arm(
                kind: .verify,
                link: id,
                delayMs: Timing.senderVerifyTimeoutMs,
                nowMs: nowMs,
                into: &effects
            )

            if currentStaged.isVerified {
                if !ungatedLinks.contains(id) {
                    ungatedLinks.insert(id)
                    effects.append(.link(epoch: state.epoch, id: id, .gate(true)))
                }
                if currentStaged.channel && !currentStaged.monitoring {
                    startMonitoring(slot: &currentStaged, nowMs: nowMs, into: &effects)
                    state.staged = currentStaged
                }
            }

        case let .failure(failure):
            bufferedControls.removeValue(forKey: id)
            handleStagedFailure(failure, nowMs: nowMs, sendBye: false, into: &effects)
        }
    }

    // MARK: - Transport & Verification

    private mutating func handleTransport(
        id: UUID,
        iceConnected: Bool,
        dtlsConnected: Bool,
        selected: LinkBoundary?,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }
        guard slot.phase != .opening else { return }

        slot.ice = iceConnected
        slot.dtls = dtlsConnected
        slot.selected = selected
        if iceConnected {
            linksWithICE.insert(id)
        }

        if isActive {
            state.active = slot
        } else {
            state.staged = slot
        }

        revalidateLink(id: id, nowMs: nowMs, newID: newID, into: &effects)
    }

    private mutating func revalidateLink(
        id: UUID,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }

        if slot.hasBoundaryMismatch {
            handleBoundaryMismatch(for: slot, isActive: isActive, nowMs: nowMs, newID: newID, into: &effects)
            return
        }

        let wasUngated = ungatedLinks.contains(id)
        let nowVerified = slot.isVerified

        if !wasUngated && nowVerified {
            ungatedLinks.insert(id)
            effects.append(.link(epoch: state.epoch, id: id, .gate(true)))
            if slot.channel && !slot.monitoring {
                startMonitoring(slot: &slot, nowMs: nowMs, into: &effects)
            }
            // Note: on re-verification when already monitoring, require new proof; never restart timers.
        } else if !nowVerified {
            if wasUngated {
                ungatedLinks.remove(id)
                effects.append(.link(epoch: state.epoch, id: id, .gate(false)))
            }
            // Gate loss suppresses sending immediately; keep deadlines running and do not start recovery.
            slot.healthy = false
        }

        if isActive {
            state.active = slot
        } else {
            state.staged = slot
        }
    }

    private mutating func handleBoundaryMismatch(
        for slot: Slot,
        isActive: Bool,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        state.violations += 1
        let msg = "Network boundary violation detected"

        if slot.hasLocalBoundaryViolation {
            // Sender halts on local violation.
            halt(
                reason: msg,
                terminalReason: .failure(.localBoundaryViolation),
                byeReason: "close",
                resetCaptureToOff: true,
                into: &effects
            )
            return
        }

        // Remote boundary mismatch: close affected link and show error.
        state.message = msg
        effects.append(.notify(msg))
        if isActive {
            removeActiveLink(byeReason: "close", nowMs: nowMs, newID: newID, into: &effects)
        } else {
            disposeStagedAndMaybeRetry(delayMs: Timing.senderRetryDelayMs, isAdvisory: false, byeReason: "close", nowMs: nowMs, into: &effects)
        }
    }

    // MARK: - Control Channel & Monitoring

    private mutating func handleChannelOpen(
        id: UUID,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }
        guard slot.phase != .opening else { return }

        slot.channel = true
        if slot.isVerified && !slot.monitoring {
            startMonitoring(slot: &slot, nowMs: nowMs, into: &effects)
        }

        if isActive {
            state.active = slot
        } else {
            state.staged = slot
        }
    }

    private mutating func startMonitoring(
        slot: inout Slot,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        slot.monitoring = true
        slot.baseline = slot.rx
        sendStateSnapshot(on: &slot, nowMs: nowMs, updateProofFloor: true, into: &effects)
        state.arm(
            kind: .snapshot,
            link: slot.id,
            delayMs: Timing.senderSnapshotIntervalMs,
            nowMs: nowMs,
            into: &effects
        )
        state.arm(
            kind: .report,
            link: slot.id,
            delayMs: Timing.senderReportDeadlineMs,
            nowMs: nowMs,
            into: &effects
        )
        if state.capture == .running {
            state.arm(
                kind: .audio,
                link: slot.id,
                delayMs: Timing.senderAudioDeadlineMs,
                nowMs: nowMs,
                into: &effects
            )
        }
    }

    private mutating func sendStateSnapshot(
        on slot: inout Slot,
        nowMs: UInt64,
        updateProofFloor: Bool,
        into effects: inout [Effect]
    ) {
        slot.sent &+= 1
        let seq = slot.sent
        slot.sentAt[seq] = nowMs
        slot.pruneSentAt(nowMs: nowMs, maxAgeMs: Timing.senderEchoedSnapshotMaxAgeMs)
        if updateProofFloor {
            slot.proofFloor = seq
        }
        let ackSeq = lastEchoableSeq[slot.id] ?? 0
        effects.append(
            .link(
                epoch: state.epoch,
                id: slot.id,
                .send(.state(seq: seq, ack: ackSeq, capture: state.capture.wireName, muted: state.muted, muteRev: state.muteRevision))
            )
        )
    }

    private mutating func publishSnapshotToOpenLinks(
        nowMs: UInt64,
        updateProofFloor: Bool,
        into effects: inout [Effect]
    ) {
        if var active = state.active, active.channel && active.committed && active.monitoring {
            sendStateSnapshot(on: &active, nowMs: nowMs, updateProofFloor: updateProofFloor, into: &effects)
            state.active = active
        }
        if var staged = state.staged, staged.channel && staged.committed && staged.monitoring {
            sendStateSnapshot(on: &staged, nowMs: nowMs, updateProofFloor: updateProofFloor, into: &effects)
            state.staged = staged
        }
    }

    private mutating func handleControl(
        id: UUID,
        control: Control,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }

        // control provenance is guaranteed by the link adapter delivering `.channelOpen`
        // before any `.control`. Any control before `.channelOpen` is a contract violation: drop it,
        // never buffer it, and never let it halt the sender.
        guard slot.channel else { return }

        // Buffer ordered post-`.channelOpen` callbacks during local answer application until success.
        if slot.phase == .applying {
            bufferedControls[id, default: []].append(control)
            return
        }

        guard slot.committed else { return }

        switch control {
        case let .health(seq, ack, rx, selected, output):
            // Validate sequence, ack, and monotonic rx.
            if seq == 0 {
                closeLinkForProtocolError(id: id, isActive: isActive, nowMs: nowMs, newID: newID, into: &effects)
                return
            }
            if seq <= slot.seen {
                // Drop stale sequence numbers.
                return
            }
            if ack > slot.sent || rx < slot.rx {
                // Future ack or decreasing rx is a protocol error.
                closeLinkForProtocolError(id: id, isActive: isActive, nowMs: nowMs, newID: newID, into: &effects)
                return
            }

            // Store seq, ack, output, selected, rx, report time.
            slot.seen = seq
            lastEchoableSeq[id] = seq
            slot.ack = ack
            slot.output = output
            slot.chosen = selected
            slot.rx = rx
            slot.lastReport = nowMs

            // While unverified, keep deadlines running and ignore progress for renewal.
            guard slot.isVerified else {
                slot.baseline = rx
                if isActive { state.active = slot } else { state.staged = slot }
                return
            }

            // A fresh report must advance seq and echo a state sent within senderEchoedSnapshotMaxAgeMs.
            let isFresh = slot.isFreshAck(ack, nowMs: nowMs, maxAgeMs: Timing.senderEchoedSnapshotMaxAgeMs)
            guard isFresh else {
                slot.baseline = rx
                if isActive { state.active = slot } else { state.staged = slot }
                return
            }

            // For incumbent A, unselected health reports must NOT renew audio progress or keep A alive
            // (neither while running nor during a known pause); retain their counts as baselines so A's
            // watchdogs expire within the named deadlines and trigger recovery via B.
            if isActive && !selected {
                slot.baseline = rx
                state.active = slot
                return
            }

            // Reset report deadline (for selected incumbent A, or for staged B while B's independent
            // .verify deadline continues governing B's attempt lifetime).
            state.arm(
                kind: .report,
                link: id,
                delayMs: Timing.senderReportDeadlineMs,
                nowMs: nowMs,
                into: &effects
            )

            // Ignore older echoes (< proofFloor) for proof and use their rx only as baseline.
            guard ack >= slot.proofFloor else {
                slot.baseline = rx
                if isActive { state.active = slot } else { state.staged = slot }
                return
            }

            // For staged B, unselected reports retain rx as baseline without claiming audio progress;
            // B's independent .verify deadline remains untouched.
            if !isActive && !selected {
                slot.baseline = rx
                state.staged = slot
                return
            }

            let hasProgress: Bool
            if state.capture == .running {
                if rx > slot.baseline {
                    slot.baseline = rx
                    slot.lastAudio = nowMs
                    state.arm(
                        kind: .audio,
                        link: id,
                        delayMs: Timing.senderAudioDeadlineMs,
                        nowMs: nowMs,
                        into: &effects
                    )
                    hasProgress = true
                } else {
                    hasProgress = false
                }
            } else if state.capture.isKnownPause {
                slot.baseline = rx
                hasProgress = true
            } else {
                hasProgress = false
            }

            if isActive { state.active = slot } else { state.staged = slot }

            // Winner / selected proof rule.
            if selected && hasProgress {
                applySelectedProof(winnerID: id, isActive: isActive, into: &effects)
            }

        case let .muteRequest(seq, requestID, wantedMuted, observedMuteRev):
            if seq == 0 || requestID == 0 {
                closeLinkForProtocolError(id: id, isActive: isActive, nowMs: nowMs, newID: newID, into: &effects)
                return
            }
            if seq <= slot.seen {
                return
            }
            slot.seen = seq
            if isActive { state.active = slot } else { state.staged = slot }

            // requests from an old/non-active link or wrong revision do nothing.
            guard isActive,
                  slot.revision == state.revision,
                  state.wanted,
                  state.captureStarted
            else {
                return
            }

            // repeats and out-of-order request IDs on this link do nothing.
            let lastID = lastMuteRequestID[id] ?? 0
            guard requestID > lastID else {
                return
            }
            lastMuteRequestID[id] = requestID

            // Route validated remote request synchronously to the single authoritative mute owner
            // (`SenderEffectRunner`) instead of mutating `state.muted` / `state.muteRevision` here.
            effects.append(
                .remoteMuteRequest(
                    epoch: state.epoch,
                    linkID: id,
                    muted: wantedMuted,
                    observedMuteRev: observedMuteRev
                )
            )

        case let .bye(seq, reason):
            if seq == 0 {
                closeLinkForProtocolError(id: id, isActive: isActive, nowMs: nowMs, newID: newID, into: &effects)
                return
            }
            if seq <= slot.seen {
                return
            }
            slot.seen = seq
            if isActive { state.active = slot } else { state.staged = slot }

            // control-channel revocation rules: a valid bye("revoked") received after `.channelOpen` on a current
            // committed link (current epoch, active revision, fresh seq > seen) halts Sender at once
            // without waiting for media-path verification, without retrying, and keeping the credential.
            if reason == "revoked" && slot.revision == state.revision {
                halt(
                    reason: "Mac revoked pairing — pair again or tap Start to retry",
                    terminalReason: .revokedByMac,
                    byeReason: "close",
                    skipByeForLink: id,
                    resetCaptureToOff: true,
                    into: &effects
                )
                return
            }

            if isActive {
                removeActiveLink(byeReason: nil, nowMs: nowMs, newID: newID, into: &effects)
            } else {
                disposeStagedAndMaybeRetry(delayMs: Timing.senderRetryDelayMs, isAdvisory: false, byeReason: nil, nowMs: nowMs, into: &effects)
            }

        case let .pong(seq, _):
            if seq == 0 {
                closeLinkForProtocolError(id: id, isActive: isActive, nowMs: nowMs, newID: newID, into: &effects)
                return
            }
            if seq <= slot.seen {
                return
            }
            slot.seen = seq
            if isActive { state.active = slot } else { state.staged = slot }

        case .state, .ping:
            // Wrong direction on Sender -> close link.
            closeLinkForProtocolError(id: id, isActive: isActive, nowMs: nowMs, newID: newID, into: &effects)
        }
    }

    private mutating func applySelectedProof(
        winnerID: UUID,
        isActive: Bool,
        into effects: inout [Effect]
    ) {
        let targetPhase: Slot.Phase = state.capture.isKnownPause ? .paused : .receiving

        if isActive {
            guard var winner = state.active, winner.id == winnerID else { return }
            winner.healthy = true
            winner.phase = targetPhase
            state.cancel(kind: .verify, link: winner.id, into: &effects)
            state.active = winner

            // Close loser B (including incomplete attempt) if present.
            if let loser = state.staged {
                closeLinkResources(loser, epoch: state.epoch, byeReason: "close", into: &effects)
                state.staged = nil
            }
        } else {
            guard var winner = state.staged, winner.id == winnerID else { return }
            let oldActive = state.active
            winner.healthy = true
            winner.phase = targetPhase
            state.cancel(kind: .verify, link: winner.id, into: &effects)

            state.active = winner
            state.staged = nil

            if let loser = oldActive {
                closeLinkResources(loser, epoch: state.epoch, byeReason: "close", into: &effects)
            }
        }

        state.cancel(kind: .retry, link: nil, into: &effects)
        state.seekingSince = nil
        state.everConnected = true
        state.advisoryRetry = false
        state.refusals.removeAll()
        state.message = nil
    }

    // MARK: - Link Closure & Failures

    private mutating func handleClosed(
        id: UUID,
        failure: SignalFailure,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        if state.active?.id == id {
            if failure == .boundaryViolation {
                state.violations += 1
                let msg = "Network boundary violation"
                state.message = msg
                effects.append(.notify(msg))
            }
            removeActiveLink(byeReason: nil, nowMs: nowMs, newID: newID, into: &effects)
        } else if state.staged?.id == id {
            handleStagedFailure(failure, nowMs: nowMs, sendBye: false, into: &effects)
        }
    }

    private mutating func closeLinkForProtocolError(
        id: UUID,
        isActive: Bool,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        if isActive {
            removeActiveLink(byeReason: nil, nowMs: nowMs, newID: newID, into: &effects)
        } else {
            disposeStagedAndMaybeRetry(delayMs: Timing.senderRetryDelayMs, isAdvisory: false, byeReason: nil, nowMs: nowMs, into: &effects)
        }
    }

    private mutating func removeActiveLink(
        byeReason: String?,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard let active = state.active else { return }
        closeLinkResources(active, epoch: state.epoch, byeReason: byeReason, into: &effects)
        state.active = nil

        guard state.wanted else { return }

        if state.seekingSince == nil && hasBegunSeeking {
            state.seekingSince = nowMs
        }

        // Keep B if present; otherwise seek immediately if wanted.
        if state.staged == nil && hasBegunSeeking {
            seekNow(nowMs: nowMs, newID: newID, into: &effects)
        }
    }

    private mutating func handleStagedFailure(
        _ failure: SignalFailure,
        nowMs: UInt64,
        sendBye: Bool,
        into effects: inout [Effect]
    ) {
        guard let staged = state.staged else { return }
        let byeReason: String? = sendBye ? "close" : nil

        switch failure {
        case .busy, .noCandidate, .internalError:
            // Authenticated Reject clears advisory history and retries at ordinary delay.
            state.refusals.removeAll()
            state.advisoryRetry = false
            let msg = failureDisplayMessage(failure)
            state.message = msg
            effects.append(.notify(msg))
            disposeStagedAndMaybeRetry(
                delayMs: Timing.senderRetryDelayMs,
                isAdvisory: false,
                byeReason: byeReason,
                nowMs: nowMs,
                into: &effects
            )

        case .plainBusy, .plainVersion:
            // Advisory plain busy/version retries at ordinary delay without recording refusal.
            let msg = failureDisplayMessage(failure)
            state.message = msg
            effects.append(.notify(msg))
            disposeStagedAndMaybeRetry(
                delayMs: Timing.senderRetryDelayMs,
                isAdvisory: false,
                byeReason: byeReason,
                nowMs: nowMs,
                into: &effects
            )

        case .notRecognised:
            // Record one time per distinct attempt (keyed by link ID).
            if state.refusals[staged.id] == nil {
                state.refusals[staged.id] = nowMs
            }
            let count = state.refusals.count
            let span: UInt64
            if let earliest = state.refusals.values.min(), let latest = state.refusals.values.max() {
                span = latest &- earliest
            } else {
                span = 0
            }

            if count >= Timing.senderRefusalHaltCount && span >= Timing.senderRefusalHaltSpanMs {
                // Halt without erasing the pairing key.
                halt(
                    reason: "Pair again or tap Start to retry",
                    terminalReason: .repeatedlyRefused,
                    byeReason: "close",
                    resetCaptureToOff: true,
                    into: &effects
                )
                return
            }

            let msg = failureDisplayMessage(failure)
            state.message = msg
            effects.append(.notify(msg))
            disposeStagedAndMaybeRetry(
                delayMs: Timing.senderAdvisoryRetryDelayMs,
                isAdvisory: true,
                byeReason: byeReason,
                nowMs: nowMs,
                into: &effects
            )

        case .boundaryViolation:
            state.violations += 1
            let msg = failureDisplayMessage(failure)
            state.message = msg
            effects.append(.notify(msg))
            disposeStagedAndMaybeRetry(
                delayMs: Timing.senderRetryDelayMs,
                isAdvisory: false,
                byeReason: byeReason,
                nowMs: nowMs,
                into: &effects
            )

        case .badTag, .malformed, .timeout, .unavailable, .cancelled:
            disposeStagedAndMaybeRetry(
                delayMs: Timing.senderRetryDelayMs,
                isAdvisory: false,
                byeReason: byeReason,
                nowMs: nowMs,
                into: &effects
            )
        }
    }

    private mutating func disposeStagedAndMaybeRetry(
        delayMs: UInt64,
        isAdvisory: Bool,
        byeReason: String?,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard let staged = state.staged else { return }
        closeLinkResources(staged, epoch: state.epoch, byeReason: byeReason, into: &effects)
        state.staged = nil

        if isSeeking {
            state.advisoryRetry = isAdvisory
            state.arm(
                kind: .retry,
                link: nil,
                delayMs: delayMs,
                nowMs: nowMs,
                into: &effects
            )
        }
    }

    private mutating func closeLinkResources(
        _ slot: Slot,
        epoch targetEpoch: UInt64,
        byeReason: String?,
        into effects: inout [Effect]
    ) {
        state.cancelAll(forLink: slot.id, epoch: targetEpoch, into: &effects)

        if let byeReason, slot.channel && slot.committed {
            let nextSeq = slot.sent &+ 1
            effects.append(.link(epoch: targetEpoch, id: slot.id, .send(.bye(seq: nextSeq, reason: byeReason))))
        }

        if ungatedLinks.remove(slot.id) != nil {
            effects.append(.link(epoch: targetEpoch, id: slot.id, .gate(false)))
        }

        effects.append(.link(epoch: targetEpoch, id: slot.id, .close))

        linksWithICE.remove(slot.id)
        lastEchoableSeq.removeValue(forKey: slot.id)
        lastMuteRequestID.removeValue(forKey: slot.id)
        bufferedControls.removeValue(forKey: slot.id)
    }

    // MARK: - Timers

    private mutating func handleFired(
        epoch eventEpoch: UInt64,
        alarm: Alarm,
        nowMs: UInt64,
        newID: () -> UUID,
        into effects: inout [Effect]
    ) {
        guard eventEpoch == state.epoch else { return }
        guard state.alarms.contains(alarm) else { return }

        // Check guard before deciding whether to rearm an early wake.
        guard isTimerGuardSatisfied(alarm) else {
            state.alarms.remove(alarm)
            return
        }

        // Rearm early wakes for the remainder of the original deadline.
        if nowMs < alarm.dueMs {
            state.rearmEarlyWake(alarm, nowMs: nowMs, into: &effects)
            return
        }

        // Consume one-shot alarm.
        state.alarms.remove(alarm)

        switch alarm.kind {
        case .retry:
            seekNow(nowMs: nowMs, newID: newID, into: &effects)

        case .open, .negotiation:
            disposeStagedAndMaybeRetry(
                delayMs: Timing.senderRetryDelayMs,
                isAdvisory: false,
                byeReason: nil,
                nowMs: nowMs,
                into: &effects
            )

        case .verify:
            guard let id = alarm.link, state.staged?.id == id else { return }
            if !linksWithICE.contains(id) {
                let msg = "Connection timed out — UDP may be restricted"
                state.message = msg
                effects.append(.notify(msg))
            }
            disposeStagedAndMaybeRetry(
                delayMs: Timing.senderRetryDelayMs,
                isAdvisory: false,
                byeReason: "close",
                nowMs: nowMs,
                into: &effects
            )

        case .snapshot:
            guard let id = alarm.link else { return }
            if var active = state.active, active.id == id {
                sendStateSnapshot(on: &active, nowMs: nowMs, updateProofFloor: false, into: &effects)
                state.active = active
            } else if var staged = state.staged, staged.id == id {
                sendStateSnapshot(on: &staged, nowMs: nowMs, updateProofFloor: false, into: &effects)
                state.staged = staged
            } else {
                return
            }
            // Periodic work rearms from now without catch-up.
            state.arm(
                kind: .snapshot,
                link: id,
                delayMs: Timing.senderSnapshotIntervalMs,
                nowMs: nowMs,
                into: &effects
            )

        case .report, .audio:
            guard let id = alarm.link else { return }
            if state.staged?.id == id {
                // If B, fail attempt.
                disposeStagedAndMaybeRetry(
                    delayMs: Timing.senderRetryDelayMs,
                    isAdvisory: false,
                    byeReason: "close",
                    nowMs: nowMs,
                    into: &effects
                )
            } else if var active = state.active, active.id == id {
                // If A, mark unhealthy, clear sending, start seeking immediately unless already seeking.
                // Keep other watchdog independent; do not rearm expired watchdog until new evidence.
                let wasSeeking = isSeeking
                active.healthy = false
                active.phase = .stalled

                if !wasSeeking {
                    state.seekingSince = nowMs
                    if active.channel && active.committed {
                        // On recovery entry send state immediately and require echo from this point for winner proof.
                        sendStateSnapshot(on: &active, nowMs: nowMs, updateProofFloor: true, into: &effects)
                    }
                    state.active = active
                    if state.staged == nil {
                        seekNow(nowMs: nowMs, newID: newID, into: &effects)
                    }
                } else {
                    state.active = active
                }
            }

        case .answer, .health, .sender, .drop, .outputRetry, .outputStop, .recheck, .muteConfirm:
            break
        }
    }

    private func isTimerGuardSatisfied(_ alarm: Alarm) -> Bool {
        guard state.wanted else { return false }

        switch alarm.kind {
        case .retry:
            return alarm.link == nil && isSeeking && state.staged == nil

        case .open:
            guard let id = alarm.link, let staged = state.staged else { return false }
            return staged.id == id && staged.phase == .opening

        case .negotiation:
            guard let id = alarm.link, let staged = state.staged else { return false }
            switch staged.phase {
            case .creating, .preparing, .negotiating, .applying:
                return staged.id == id
            default:
                return false
            }

        case .verify:
            guard let id = alarm.link, let staged = state.staged else { return false }
            return staged.id == id && staged.phase == .verifying

        case .snapshot:
            guard let id = alarm.link, let slot = slot(for: id) else { return false }
            return slot.channel && slot.committed && slot.monitoring

        case .report:
            guard let id = alarm.link, let slot = slot(for: id) else { return false }
            return slot.monitoring

        case .audio:
            guard let id = alarm.link, let slot = slot(for: id) else { return false }
            return slot.monitoring && state.capture == .running

        case .answer, .health, .sender, .drop, .outputRetry, .outputStop, .recheck, .muteConfirm:
            return false
        }
    }

    private func slot(for id: UUID) -> Slot? {
        if let active = state.active, active.id == id { return active }
        if let staged = state.staged, staged.id == id { return staged }
        return nil
    }

    private func failureDisplayMessage(_ failure: SignalFailure) -> String {
        switch failure {
        case .busy, .plainBusy:
            "Mac is busy with another attempt"
        case .plainVersion:
            "Update SkyMic on both devices"
        case .noCandidate:
            "No usable Tailscale UDP candidate"
        case .internalError:
            "Mac rejected session with an internal error"
        case .notRecognised:
            "Mac did not recognise this device"
        case .boundaryViolation:
            "Network boundary violation"
        case .badTag, .malformed, .timeout, .unavailable, .cancelled:
            "Connection attempt failed"
        }
    }
}
