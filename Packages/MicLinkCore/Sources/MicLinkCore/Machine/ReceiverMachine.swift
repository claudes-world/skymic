// SPDX-License-Identifier: MIT

import Foundation

/// Authoritative cause of an active link stall on `ReceiverMachine`,
/// tracked independently of snapshot age and unrelated diagnostic messages.
public enum ReceiverStallCause: Equatable, Sendable {
    case missingAudio
    case missingControl
}

/// Pending remote mute request awaiting confirmation from the iPad's `state` snapshot.
public struct ReceiverPendingMuteRequest: Equatable, Sendable {
    public let linkID: UUID
    public let requestID: UInt64
    public let desiredMuted: Bool
    public let baseMuteRevision: UInt64
    public let requestedAtMs: UInt64

    public init(
        linkID: UUID,
        requestID: UInt64,
        desiredMuted: Bool,
        baseMuteRevision: UInt64 = 0,
        requestedAtMs: UInt64
    ) {
        self.linkID = linkID
        self.requestID = requestID
        self.desiredMuted = desiredMuted
        self.baseMuteRevision = baseMuteRevision
        self.requestedAtMs = requestedAtMs
    }
}

/// Three-state mute display classification on the Mac receiver.
public enum ReceiverMuteDisplayState: Equatable, Sendable {
    case unmuted
    case muted
    case unknown
}

/// Plain error surfaced when a Mac remote mute request is not confirmed by the iPad within 3 seconds.
public enum ReceiverMuteError: Equatable, Sendable {
    case timedOut(desiredMuted: Bool)

    public var displayText: String {
        switch self {
        case .timedOut(desiredMuted: true):
            "Device did not confirm mute"
        case .timedOut(desiredMuted: false):
            "Device did not confirm unmute"
        }
    }
}

/// Pure state machine for the Mac receiver.
///
/// No clock, no tasks, no networking, no disk/log I/O. Every duration uses `Timing`.
public struct ReceiverMachine: Machine, Equatable, Sendable {
    public private(set) var state: MachineState

    private static let missingControlMessage = "Missing control from iPad"
    private static let missingAudioMessage = "Missing audio from iPad"
    private static let controlDelayedMessage = "Connection impaired — control from iPad delayed"

    /// Currently routed playout link ID (at most one; always verified `active` in `.receiving`).
    public private(set) var routedLinkID: UUID? = nil

    /// Links whose control channel exceeded the 3000 ms sender deadline without a subsequent verified snapshot
    /// . Shown to the user as an impaired connection; cleared by the next verified snapshot.
    public private(set) var controlDelayedLinks: Set<UUID> = []

    /// Links whose remote mute request timed out without a subsequent fresh verified snapshot
    /// . Cleared by the next fresh verified snapshot or link change.
    public private(set) var muteUnconfirmedLinks: Set<UUID> = []

    /// Authoritative stall cause for `state.active` when `state.active?.phase == .stalled`, nil otherwise.
    public private(set) var activeStallCause: ReceiverStallCause? = nil

    /// Pending remote mute request awaiting confirmation from the iPad's `state` snapshot.
    public private(set) var pendingMuteRequest: ReceiverPendingMuteRequest? = nil

    /// Most recent unconfirmed mute timeout error, cleared on confirmation, new request, or link change.
    public private(set) var lastMuteError: ReceiverMuteError? = nil

    /// True when the active link's control channel is currently marked delayed (impaired connection).
    public var isControlDelayed: Bool {
        guard let activeID = state.active?.id else { return false }
        return controlDelayedLinks.contains(activeID)
    }

    /// True when the active link's mute state is unconfirmed due to expired control or an unanswered mute request
    /// (evaluated without checking wall/monotonic snapshot age).
    public var isMuteStateUnknown: Bool {
        guard let active = state.active,
              active.phase == .receiving || active.phase == .paused
        else { return false }
        return controlDelayedLinks.contains(active.id)
            || muteUnconfirmedLinks.contains(active.id)
            || active.lastSnapshot == nil
    }

    /// True when the active link's mute state cannot be trusted at `nowMs` because the last confirmed
    /// `state` snapshot is older than the control timeout (`Timing.receiverSenderDeadlineMs`) or a
    /// remote mute request timed out without a subsequent fresh verified snapshot.
    public func isMuteStateUnknown(at nowMs: UInt64) -> Bool {
        guard let active = state.active,
              active.phase == .receiving || active.phase == .paused
        else { return false }
        if controlDelayedLinks.contains(active.id) || muteUnconfirmedLinks.contains(active.id) {
            return true
        }
        guard let lastSnapshot = active.lastSnapshot else {
            return true
        }
        if nowMs >= lastSnapshot && (nowMs - lastSnapshot) >= Timing.receiverSenderDeadlineMs {
            return true
        }
        return false
    }

    /// Three-state mute display classification (`unmuted`, `muted`, `unknown`) at `nowMs`.
    public func muteDisplayState(at nowMs: UInt64) -> ReceiverMuteDisplayState {
        guard let active = state.active else { return .unmuted }
        if isMuteStateUnknown(at: nowMs) {
            return .unknown
        }
        return active.muted ? .muted : .unmuted
    }

    /// True when the receiver currently has an authenticated, verified active link capable of carrying
    /// a remote mute request.
    public var canRequestMute: Bool {
        guard !state.isShutdown,
              !state.asleep,
              let active = state.active,
              active.committed,
              active.channel,
              active.isVerified,
              active.revision == state.revision
        else {
            return false
        }
        switch active.phase {
        case .receiving, .paused:
            return true
        default:
            return false
        }
    }

    /// True when the receiver may request remote UNMUTE (`desiredMuted == false`):
    /// requires `canRequestMute`, active link in `.receiving` with running capture (not paused),
    /// and Mac sound output `.running` (available).
    public var canRequestUnmute: Bool {
        guard canRequestMute,
              let active = state.active,
              active.phase == .receiving,
              active.capture == CaptureStateWireName.runningName,
              state.output == .running
        else {
            return false
        }
        return true
    }

    /// True when the receiver may submit a remote mute/unmute request for `desiredMuted`.
    /// Mute (`true`) stays available whenever `canRequestMute` holds; Unmute (`false`) requires `canRequestUnmute`.
    public func canRequestMute(desiredMuted: Bool) -> Bool {
        desiredMuted ? canRequestMute : canRequestUnmute
    }

    /// Sequence number of the most recent verified `state` snapshot on `state.active` (`0` if none).
    /// Advances strictly on verified `Control.state` messages, never on `ping` or other controls.
    public var activeLastVerifiedStateSeq: UInt64 {
        guard let activeID = state.active?.id else { return 0 }
        return lastVerifiedStateSeqByLink[activeID] ?? 0
    }

    private var outputOpenInFlight: Bool = false
    private var lastEchoableSeq: [UUID: UInt64] = [:]
    private var lastVerifiedStateSeqByLink: [UUID: UInt64] = [:]
    private var lastSentMuteRequestID: [UUID: UInt64] = [:]
    /// Staged links whose `.created(.success)` transition has been consumed and `.answer` dispatched.
    private var answerDispatchedLinks: Set<UUID> = []
    /// Links that have completed boundary verification at least once (never replaceable).
    private var everVerifiedLinks: Set<UUID> = []
    /// Timestamps of the latest verified known-pause snapshot per link (invalidated on any verification loss,
    /// non-pause snapshot, unverified snapshot, or control stall).
    private var verifiedPauseProofAt: [UUID: UInt64] = [:]

    public init(state: MachineState = MachineState()) {
        self.state = state
    }

    private var hasCommittedLinks: Bool {
        (state.active?.committed == true) || (state.staged?.committed == true)
    }

    // MARK: - Machine Protocol

    public mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
        _ = newID
        guard !state.isShutdown else { return [] }
        var effects: [Effect] = []

        switch event {
        case .shutdown:
            handleShutdown(into: &effects)

        case let .boot(port):
            guard !state.asleep else { return [] }
            state.port = port
            reconcileListener(nowMs: nowMs, into: &effects)

        case .wake:
            state.asleep = false
            if state.blackHolePresent == false && !hasCommittedLinks && state.output != .running {
                state.output = .deviceMissing
            }
            reconcileListener(nowMs: nowMs, into: &effects)

        case .sleep:
            handleSleep(into: &effects)

        case .pathChanged:
            handlePathChanged(nowMs: nowMs, into: &effects)

        case let .listenerFailed(token):
            guard !state.asleep, token == state.listenerToken else { return [] }
            // Only a subsequent live listener failure requests an immediate refresh.
            guard case .listening = state.listener else { return [] }
            reconcileListener(nowMs: nowMs, into: &effects)

        case let .listener(token, newListenerState, invalidLinks):
            handleListenerResult(
                token: token,
                newListenerState: newListenerState,
                invalidLinks: invalidLinks,
                nowMs: nowMs,
                into: &effects
            )

        case let .pairing(active):
            guard !state.asleep else { return [] }
            state.pairing = active

        case let .credential(active: newRevision):
            handleCredential(newRevision, nowMs: nowMs, into: &effects)

        case let .storeFailed(message):
            guard !state.asleep else { return [] }
            state.message = message
            effects.append(.notify(message))

        case let .offer(id, ticket, peer, revision, session, boundary, sdp):
            handleOffer(
                id: id,
                ticket: ticket,
                peer: peer,
                revision: revision,
                session: session,
                boundary: boundary,
                sdp: sdp,
                nowMs: nowMs,
                into: &effects
            )

        case let .cancelled(id, ticket):
            handleCancelled(id: id, ticket: ticket, nowMs: nowMs, into: &effects)

        case let .replied(id, ticket, result):
            handleReplied(id: id, ticket: ticket, result: result, nowMs: nowMs, into: &effects)

        case let .output(token, newOutputState):
            handleOutput(token: token, newOutputState: newOutputState, nowMs: nowMs, into: &effects)

        case .deviceReturned:
            guard !state.asleep else { return [] }
            handleBlackHolePresent(true, nowMs: nowMs, into: &effects)

        case let .blackHolePresent(present):
            handleBlackHolePresent(present, nowMs: nowMs, into: &effects)

        case let .requestMute(desiredMuted):
            handleRequestMute(desiredMuted, nowMs: nowMs, into: &effects)

        case let .link(eventEpoch, id, linkEvent):
            handleLinkEvent(epoch: eventEpoch, id: id, linkEvent: linkEvent, nowMs: nowMs, into: &effects)

        case let .fired(eventEpoch, alarm):
            handleFired(epoch: eventEpoch, alarm: alarm, nowMs: nowMs, into: &effects)

        // Sender-only events are ignored on Receiver.
        case .start, .stop, .mute, .publishStateSnapshot, .settings, .foreground, .permission, .capture, .startFailed:
            break
        }

        return effects
    }

    // MARK: - Listener & Sleep

    private func hasCreatedPeer(_ slot: Slot) -> Bool {
        slot.committed || answerDispatchedLinks.contains(slot.id)
    }

    private mutating func handlePathChanged(nowMs: UInt64, into effects: inout [Effect]) {
        guard !state.asleep else { return }

        // Immediate gating on path uncertainty:
        // Invalidate selected-pair evidence on both receiver links immediately, detach any active route,
        // clear selection, publish unselected health immediately, reset packet baselines, and preserve
        // all existing deadlines. Fresh positive transport evidence followed by qualifying progress is
        // required before routing or paused selection again.
        if var active = state.active {
            let wasSelected = isSelectedForHealth(active, isActive: true)
            active.selected = nil
            active.chosen = false
            if routedLinkID == active.id {
                effects.append(.route(from: active.id, to: nil))
                routedLinkID = nil
            }
            if active.phase == .receiving || active.phase == .paused {
                active.phase = .verifying
            }
            active.baseline = active.rx
            active.lastSnapshot = nil
            verifiedPauseProofAt.removeValue(forKey: active.id)
            if wasSelected && active.channel && active.committed && active.monitoring {
                sendHealth(on: &active, isSelected: false, nowMs: nowMs, into: &effects)
            }
            state.active = active
            ensureActiveHasRemovalAlarm(nowMs: nowMs, into: &effects)
        }

        if var staged = state.staged {
            staged.selected = nil
            staged.chosen = false
            if staged.phase == .receiving || staged.phase == .paused {
                staged.phase = .verifying
            }
            staged.baseline = staged.rx
            staged.lastSnapshot = nil
            verifiedPauseProofAt.removeValue(forKey: staged.id)
            state.staged = staged
        }

        // Emit link-scoped recheckBoundary ONLY for surviving links whose RTC peer has been created.
        if let active = state.active, hasCreatedPeer(active) {
            effects.append(.link(epoch: state.epoch, id: active.id, .recheckBoundary))
        }
        if let staged = state.staged, hasCreatedPeer(staged) {
            effects.append(.link(epoch: state.epoch, id: staged.id, .recheckBoundary))
        }

        reconcileListener(nowMs: nowMs, into: &effects)
    }

    private mutating func reconcileListener(nowMs: UInt64, into effects: inout [Effect]) {
        state.listenerToken &+= 1
        effects.append(.listen(token: state.listenerToken, port: state.port))
        state.arm(
            kind: .recheck,
            link: nil,
            delayMs: Timing.receiverRecheckIntervalMs,
            nowMs: nowMs,
            into: &effects
        )
    }

    private mutating func handleListenerResult(
        token: UInt64,
        newListenerState: ListenerState,
        invalidLinks: Set<UUID>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard !state.asleep, token == state.listenerToken else { return }
        state.listener = newListenerState

        // Determine both invalid links before mutation and remove invalid staged B first so
        // removing A cannot promote an invalid paused B into active.
        // A socket failure alone (.unavailable / .portInUse / .stopped) leaves valid media alone unless listed in invalidLinks.
        let invalidStaged = state.staged.flatMap { slot in
            isLinkInvalidated(slot, listener: newListenerState, invalidLinks: invalidLinks) ? slot : nil
        }
        let invalidActive = state.active.flatMap { slot in
            isLinkInvalidated(slot, listener: newListenerState, invalidLinks: invalidLinks) ? slot : nil
        }

        if let staged = invalidStaged {
            let ticketReply: Reply? = (staged.phase == .answering && staged.ticket != nil) ? .close : nil
            removeLink(id: staged.id, byeReason: "close", ticketReply: ticketReply, nowMs: nowMs, into: &effects)
        }
        if let active = invalidActive {
            removeLink(id: active.id, byeReason: "close", ticketReply: nil, nowMs: nowMs, into: &effects)
        }
    }

    private func isLinkInvalidated(
        _ slot: Slot,
        listener: ListenerState,
        invalidLinks: Set<UUID>
    ) -> Bool {
        if invalidLinks.contains(slot.id) {
            return true
        }
        if case let .listening(address, index, _) = listener, let boundary = slot.boundary {
            return boundary.localAddress != address || boundary.localInterfaceIndex != index
        }
        return false
    }

    private mutating func handleSleep(into effects: inout [Effect]) {
        guard !state.asleep else { return }
        let oldEpoch = state.epoch
        state.asleep = true

        // Cancel pairing.
        state.pairing = false
        effects.append(.cancelPairing)

        // Stop listener and invalidate listener token.
        state.listenerToken &+= 1
        state.listener = .stopped
        effects.append(.listen(token: state.listenerToken, port: nil))

        // Cancel all timers under old epoch.
        state.cancelAllAlarms(epoch: oldEpoch, into: &effects)

        // Detach playout route immediately.
        if let routed = routedLinkID {
            effects.append(.route(from: routed, to: nil))
            routedLinkID = nil
        }

        // Invalidate tickets and close both links under old epoch.
        if let active = state.active {
            closeLinkResources(active, epoch: oldEpoch, byeReason: "sleep", ticketReply: nil, into: &effects)
            state.active = nil
        }
        if let staged = state.staged {
            let reply: Reply? = (staged.phase == .answering && staged.ticket != nil) ? .close : nil
            closeLinkResources(staged, epoch: oldEpoch, byeReason: "sleep", ticketReply: reply, into: &effects)
            state.staged = nil
        }

        state.peer = nil
        activeStallCause = nil
        pendingMuteRequest = nil
        lastMuteError = nil
        clearDiagnosticMessageIfPresent()
        lastEchoableSeq.removeAll()
        lastVerifiedStateSeqByLink.removeAll()
        lastSentMuteRequestID.removeAll()
        controlDelayedLinks.removeAll()
        muteUnconfirmedLinks.removeAll()
        answerDispatchedLinks.removeAll()
        everVerifiedLinks.removeAll()
        verifiedPauseProofAt.removeAll()

        // Stop output immediately and invalidate output token.
        state.outputToken &+= 1
        outputOpenInFlight = false
        state.output = .stopped
        effects.append(.output(token: state.outputToken, run: false))

        // Advance receiver epoch on sleep.
        state.epoch &+= 1
    }

    private mutating func handleShutdown(into effects: inout [Effect]) {
        guard !state.isShutdown else { return }
        let oldEpoch = state.epoch
        state.isShutdown = true

        // Cancel pairing.
        state.pairing = false
        effects.append(.cancelPairing)

        // Stop listener with a fresh token.
        state.listenerToken &+= 1
        state.listener = .stopped
        effects.append(.listen(token: state.listenerToken, port: nil))

        // Cancel all timers under old epoch.
        state.cancelAllAlarms(epoch: oldEpoch, into: &effects)

        // Detach playout route immediately.
        if let routed = routedLinkID {
            effects.append(.route(from: routed, to: nil))
            routedLinkID = nil
        }

        // Invalidate tickets and close both links under old epoch.
        if let active = state.active {
            closeLinkResources(active, epoch: oldEpoch, byeReason: "close", ticketReply: nil, into: &effects)
            state.active = nil
        }
        if let staged = state.staged {
            let reply: Reply? = (staged.phase == .answering && staged.ticket != nil) ? .close : nil
            closeLinkResources(staged, epoch: oldEpoch, byeReason: "close", ticketReply: reply, into: &effects)
            state.staged = nil
        }

        state.peer = nil
        activeStallCause = nil
        pendingMuteRequest = nil
        lastMuteError = nil
        clearDiagnosticMessageIfPresent()
        lastEchoableSeq.removeAll()
        lastVerifiedStateSeqByLink.removeAll()
        lastSentMuteRequestID.removeAll()
        controlDelayedLinks.removeAll()
        muteUnconfirmedLinks.removeAll()
        answerDispatchedLinks.removeAll()
        everVerifiedLinks.removeAll()
        verifiedPauseProofAt.removeAll()

        // Stop output immediately with a fresh token (guaranteed > any prior sleep token).
        state.outputToken &+= 1
        outputOpenInFlight = false
        state.output = .stopped
        effects.append(.output(token: state.outputToken, run: false))

        // Advance receiver epoch on shutdown.
        state.epoch &+= 1
    }

    // MARK: - Credential Changes

    private mutating func handleCredential(
        _ newRevision: UUID?,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        let oldRevision = state.revision
        state.revision = newRevision

        // Ignore work while asleep; active/staged are already empty.
        guard !state.asleep else { return }

        // Unrelated pending expiry preserves the active revision and its links.
        guard newRevision != oldRevision else { return }

        let invalidStaged = state.staged.flatMap { $0.revision != newRevision ? $0 : nil }
        let invalidActive = state.active.flatMap { $0.revision != newRevision ? $0 : nil }

        if let staged = invalidStaged {
            let reply: Reply? = (staged.phase == .answering && staged.ticket != nil) ? .notRecognised : nil
            removeLink(id: staged.id, byeReason: "revoked", ticketReply: reply, nowMs: nowMs, into: &effects)
        }
        if let active = invalidActive {
            removeLink(id: active.id, byeReason: "revoked", ticketReply: nil, nowMs: nowMs, into: &effects)
        }
    }

    // MARK: - Offer Admission & Answer Negotiation

    private mutating func handleOffer(
        id: UUID,
        ticket: UUID,
        peer: DeviceID,
        revision: UUID,
        session: UUID,
        boundary: LinkBoundary,
        sdp: Data,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard !state.asleep else {
            effects.append(.reply(id: id, ticket: ticket, .close))
            return
        }

        guard let activeRevision = state.revision, activeRevision == revision else {
            effects.append(.reply(id: id, ticket: ticket, .notRecognised))
            return
        }

        guard isBoundaryCurrentlyAvailable(boundary) else {
            effects.append(.reply(id: id, ticket: ticket, .close))
            return
        }

        if state.active?.session == session || state.active?.id == id {
            effects.append(.reply(id: id, ticket: ticket, .busy))
            return
        }

        if let existing = state.staged {
            // an authenticated Offer with the same peer and active revision
            // but a new session replaces that peer's unverified, audio-free staged link.
            // Verified links, active links, links carrying audio, duplicate sessions, and other peers get busy.
            let canReplace = existing.peer == peer
                && existing.revision == revision
                && existing.session != session
                && existing.id != id
                && !existing.isVerified
                && !everVerifiedLinks.contains(existing.id)
                && existing.rx == 0
                && routedLinkID != existing.id

            guard canReplace else {
                effects.append(.reply(id: id, ticket: ticket, .busy))
                return
            }

            guard isValidSDP(sdp) else {
                effects.append(.reply(id: id, ticket: ticket, .internalError))
                return
            }

            let ticketReply: Reply? = (existing.phase == .answering && existing.ticket != nil) ? .close : nil
            removeLink(id: existing.id, byeReason: "close", ticketReply: ticketReply, nowMs: nowMs, into: &effects)
        } else {
            guard isValidSDP(sdp) else {
                effects.append(.reply(id: id, ticket: ticket, .internalError))
                return
            }
        }

        var slot = Slot(
            id: id,
            session: session,
            revision: revision,
            peer: peer,
            phase: .answering
        )
        slot.ticket = ticket
        slot.boundary = boundary
        slot.offer = sdp
        state.staged = slot

        state.arm(
            kind: .answer,
            link: id,
            delayMs: Timing.receiverAnswerTimeoutMs,
            nowMs: nowMs,
            into: &effects
        )
        effects.append(.link(epoch: state.epoch, id: id, .create(boundary)))
    }

    private func isBoundaryCurrentlyAvailable(_ boundary: LinkBoundary) -> Bool {
        guard !boundary.localAddress.isEmpty, !boundary.remoteAddress.isEmpty else {
            return false
        }
        guard case let .listening(address, index, _) = state.listener else {
            return false
        }
        return boundary.localAddress == address && boundary.localInterfaceIndex == index
    }

    private mutating func handleCancelled(
        id: UUID,
        ticket: UUID,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard !state.asleep,
              let staged = state.staged,
              staged.id == id,
              staged.phase == .answering,
              staged.ticket == ticket
        else {
            return
        }
        removeLink(id: id, byeReason: nil, ticketReply: .close, nowMs: nowMs, into: &effects)
    }

    private mutating func handleReplied(
        id: UUID,
        ticket: UUID,
        result: Result<Void, SignalFailure>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard !state.asleep,
              var staged = state.staged,
              staged.id == id,
              staged.committed,
              staged.ticket == ticket
        else {
            return
        }

        // Release ticket once reply write result is observed.
        staged.ticket = nil
        state.staged = staged

        if case .failure = result {
            removeLink(id: id, byeReason: nil, ticketReply: nil, nowMs: nowMs, into: &effects)
        }
    }

    // MARK: - Link Events

    private mutating func handleLinkEvent(
        epoch eventEpoch: UInt64,
        id: UUID,
        linkEvent: LinkEvent,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard eventEpoch == state.epoch, !state.asleep else { return }
        guard state.active?.id == id || state.staged?.id == id else { return }

        switch linkEvent {
        case let .created(result):
            handleCreated(id: id, result: result, nowMs: nowMs, into: &effects)

        case let .answerReady(ticket, revision, result):
            handleAnswerReady(id: id, ticket: ticket, revision: revision, result: result, nowMs: nowMs, into: &effects)

        case let .transport(iceConnected, dtlsConnected, selected):
            handleTransport(
                id: id,
                iceConnected: iceConnected,
                dtlsConnected: dtlsConnected,
                selected: selected,
                nowMs: nowMs,
                into: &effects
            )

        case .channelOpen:
            handleChannelOpen(id: id, nowMs: nowMs, into: &effects)

        case let .control(control):
            handleControl(id: id, control: control, nowMs: nowMs, into: &effects)

        case let .packets(rxCount):
            handlePackets(id: id, rxCount: rxCount, nowMs: nowMs, into: &effects)

        case let .closed(failure):
            handleClosed(id: id, failure: failure, nowMs: nowMs, into: &effects)

        // Sender-only link events are ignored on Receiver.
        case .opened, .prepared, .negotiated, .applied:
            break
        }
    }

    private mutating func handleCreated(
        id: UUID,
        result: Result<Void, SignalFailure>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard let staged = state.staged,
              staged.id == id,
              staged.phase == .answering,
              !answerDispatchedLinks.contains(id),
              let ticket = staged.ticket,
              let offer = staged.offer
        else {
            return
        }

        switch result {
        case .success:
            answerDispatchedLinks.insert(id)
            effects.append(.link(epoch: state.epoch, id: id, .answer(ticket: ticket, revision: staged.revision, offer: offer)))

        case let .failure(failure):
            removeLink(id: id, byeReason: nil, ticketReply: replyForFailure(failure), nowMs: nowMs, into: &effects)
        }
    }

    private mutating func handleAnswerReady(
        id: UUID,
        ticket: UUID,
        revision: UUID?,
        result: Result<Data, SignalFailure>,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard var staged = state.staged,
              staged.id == id,
              staged.phase == .answering,
              answerDispatchedLinks.contains(id),
              staged.ticket == ticket
        else {
            return
        }

        switch result {
        case let .failure(failure):
            let reply: Reply
            if revision == nil || revision != state.revision {
                reply = .notRecognised
            } else {
                reply = replyForFailure(failure)
            }
            removeLink(id: id, byeReason: nil, ticketReply: reply, nowMs: nowMs, into: &effects)

        case let .success(answerSDP):
            // In one serialized step recheck ticket, boundary, awake, exact active revision, and session.
            // A nil answer revision fails closed.
            guard let rev = revision,
                  let activeRevision = state.revision,
                  rev == activeRevision,
                  rev == staged.revision
            else {
                removeLink(id: id, byeReason: nil, ticketReply: .notRecognised, nowMs: nowMs, into: &effects)
                return
            }

            guard let boundary = staged.boundary, isBoundaryCurrentlyAvailable(boundary) else {
                removeLink(id: id, byeReason: nil, ticketReply: .close, nowMs: nowMs, into: &effects)
                return
            }

            if state.active?.session == staged.session {
                removeLink(id: id, byeReason: nil, ticketReply: .busy, nowMs: nowMs, into: &effects)
                return
            }

            guard isValidSDP(answerSDP) else {
                removeLink(id: id, byeReason: nil, ticketReply: .internalError, nowMs: nowMs, into: &effects)
                return
            }

            let wasIdle = !hasCommittedLinks

            answerDispatchedLinks.remove(id)
            state.cancel(kind: .answer, link: id, into: &effects)
            staged.committed = true
            staged.phase = .verifying
            state.staged = staged

            // Enqueue Answer once.
            effects.append(.reply(id: id, ticket: ticket, .answer(answerSDP)))

            // Start output lifetime on first committed link.
            if wasIdle {
                onFirstCommittedLink(nowMs: nowMs, into: &effects)
            }

            state.arm(
                kind: .verify,
                link: id,
                delayMs: Timing.receiverVerifyTimeoutMs,
                nowMs: nowMs,
                into: &effects
            )

            // Evaluate any saved transport evidence (e.g. early mismatch or early readiness).
            if staged.hasBoundaryMismatch {
                state.violations += 1
                let msg = "Network boundary violation detected"
                state.message = msg
                effects.append(.notify(msg))
                removeLink(id: id, byeReason: "close", ticketReply: nil, nowMs: nowMs, into: &effects)
                return
            }

            if staged.isVerified {
                everVerifiedLinks.insert(id)
                if staged.channel && !staged.monitoring {
                    startMonitoringAndEvaluate(id: id, isActive: false, nowMs: nowMs, into: &effects)
                }
            }
        }
    }

    // MARK: - Transport & Verification

    private mutating func handleTransport(
        id: UUID,
        iceConnected: Bool,
        dtlsConnected: Bool,
        selected: LinkBoundary?,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }

        let wasVerified = slot.isVerified
        let wasSelected = isSelectedForHealth(slot, isActive: isActive)
        slot.ice = iceConnected
        slot.dtls = dtlsConnected
        slot.selected = selected

        if isActive { state.active = slot } else { state.staged = slot }

        if slot.hasBoundaryMismatch {
            state.violations += 1
            let msg = "Network boundary violation detected"
            state.message = msg
            effects.append(.notify(msg))
            let ticketReply: Reply? = (!isActive && slot.phase == .answering && slot.ticket != nil) ? .close : nil
            removeLink(id: id, byeReason: "close", ticketReply: ticketReply, nowMs: nowMs, into: &effects)
            return
        }

        let nowVerified = slot.isVerified
        if nowVerified {
            everVerifiedLinks.insert(id)
        }

        if wasVerified && !nowVerified {
            // On lost verification suppress selection and routing until ready again and fresh proof arrives.
            // Invalidate paused-selection proof immediately; keep watchdogs running and preserve
            // the running-audio recovery rule (capture == "running" stays intact).
            slot.chosen = false
            if routedLinkID == id {
                effects.append(.route(from: id, to: nil))
                routedLinkID = nil
            }
            if slot.phase == .receiving || slot.phase == .paused {
                slot.phase = .verifying
            }
            slot.baseline = slot.rx
            slot.lastSnapshot = nil
            verifiedPauseProofAt.removeValue(forKey: id)
            if isActive && wasSelected && slot.channel && slot.committed && slot.monitoring {
                sendHealth(on: &slot, isSelected: false, nowMs: nowMs, into: &effects)
            }
            if isActive {
                state.active = slot
                ensureActiveHasRemovalAlarm(nowMs: nowMs, into: &effects)
            } else {
                state.staged = slot
            }
        } else if !nowVerified {
            verifiedPauseProofAt.removeValue(forKey: id)
        } else if !wasVerified && nowVerified {
            if slot.channel && !slot.monitoring {
                startMonitoringAndEvaluate(id: id, isActive: isActive, nowMs: nowMs, into: &effects)
            } else if slot.monitoring {
                // Re-verified: require fresh proof beyond current rx.
                slot.baseline = slot.rx
                if isActive { state.active = slot } else { state.staged = slot }
                if slot.capture == CaptureStateWireName.runningName && slot.phase != .stalled {
                    state.armIfNotArmed(
                        kind: .audio,
                        link: id,
                        delayMs: Timing.receiverAudioDeadlineMs,
                        nowMs: nowMs,
                        into: &effects
                    )
                }
            }
        }
    }

    // MARK: - Control Channel, Snapshots & RTP

    private mutating func handleChannelOpen(
        id: UUID,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }

        slot.channel = true
        if isActive { state.active = slot } else { state.staged = slot }

        if slot.isVerified && !slot.monitoring {
            startMonitoringAndEvaluate(id: id, isActive: isActive, nowMs: nowMs, into: &effects)
        }
    }

    private mutating func startMonitoringAndEvaluate(
        id: UUID,
        isActive: Bool,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }
        slot.monitoring = true
        slot.baseline = slot.rx
        sendHealth(on: &slot, isSelected: isSelectedForHealth(slot, isActive: isActive), nowMs: nowMs, into: &effects)
        if isActive { state.active = slot } else { state.staged = slot }

        state.arm(
            kind: .health,
            link: id,
            delayMs: Timing.receiverHealthIntervalMs,
            nowMs: nowMs,
            into: &effects
        )
        state.arm(
            kind: .sender,
            link: id,
            delayMs: Timing.receiverSenderDeadlineMs,
            nowMs: nowMs,
            into: &effects
        )

        // Re-evaluate if a snapshot arrived before readiness completed.
        guard let capture = slot.capture else { return }
        if capture == CaptureStateWireName.runningName {
            state.armIfNotArmed(
                kind: .audio,
                link: id,
                delayMs: Timing.receiverAudioDeadlineMs,
                nowMs: nowMs,
                into: &effects
            )
        } else if CaptureStateWireName.isKnownPause(capture), isSnapshotCurrent(slot, nowMs: nowMs) {
            evaluatePausedSelection(id: id, isActive: isActive, nowMs: nowMs, into: &effects)
        }
    }

    private func isSelectedForHealth(_ slot: Slot, isActive: Bool) -> Bool {
        guard isActive, slot.chosen, slot.isVerified, slot.revision == state.revision else {
            return false
        }
        switch slot.phase {
        case .receiving:
            return routedLinkID == slot.id
        case .paused:
            return true
        default:
            return false
        }
    }

    private mutating func sendHealth(
        on slot: inout Slot,
        isSelected: Bool,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        slot.sent &+= 1
        let seq = slot.sent
        slot.sentAt[seq] = nowMs
        slot.pruneSentAt(nowMs: nowMs, maxAgeMs: Timing.receiverRaceHealthAckMaxAgeMs)
        let ackSeq = lastEchoableSeq[slot.id] ?? 0
        let outputAvailable = (state.output == .running)
        slot.output = outputAvailable
        effects.append(
            .link(
                epoch: state.epoch,
                id: slot.id,
                .send(.health(seq: seq, ack: ackSeq, rx: slot.rx, selected: isSelected, output: outputAvailable))
            )
        )
        retryOutstandingMuteIfNeeded(on: &slot, isSelected: isSelected, into: &effects)
    }

    /// retry an outstanding Mute on the same verified active link
    /// immediately after a fresh selected health report, reusing the original `requestID` and
    /// `baseMuteRevision` with a fresh control `seq` and keeping the original `.muteConfirm`
    /// deadline untouched. Never retries across link replacement and never retries Unmute.
    private mutating func retryOutstandingMuteIfNeeded(
        on slot: inout Slot,
        isSelected: Bool,
        into effects: inout [Effect]
    ) {
        guard isSelected,
              !state.isShutdown,
              !state.asleep,
              let pending = pendingMuteRequest,
              pending.desiredMuted,
              pending.linkID == slot.id,
              state.active?.id == slot.id,
              slot.committed,
              slot.channel,
              slot.monitoring,
              slot.isVerified,
              slot.revision == state.revision,
              slot.chosen,
              (slot.phase == .receiving || slot.phase == .paused)
        else {
            return
        }
        slot.sent &+= 1
        let retrySeq = slot.sent
        effects.append(
            .link(
                epoch: state.epoch,
                id: slot.id,
                .send(.muteRequest(seq: retrySeq, id: pending.requestID, muted: true, muteRev: pending.baseMuteRevision))
            )
        )
    }

    private mutating func sendHealthToCommittedLinks(nowMs: UInt64, into effects: inout [Effect]) {
        if var active = state.active, active.channel && active.committed && active.monitoring {
            sendHealth(on: &active, isSelected: isSelectedForHealth(active, isActive: true), nowMs: nowMs, into: &effects)
            state.active = active
        }
        if var staged = state.staged, staged.channel && staged.committed && staged.monitoring {
            sendHealth(on: &staged, isSelected: false, nowMs: nowMs, into: &effects)
            state.staged = staged
        }
    }

    private mutating func handleControl(
        id: UUID,
        control: Control,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }
        // Control messages arrive over `ctl`; ignore out-of-order control before commit and channel open.
        guard slot.committed, slot.channel else { return }

        switch control {
        case let .state(seq, ack, capture, muted, muteRev):
            if seq == 0 {
                removeLink(id: id, byeReason: nil, ticketReply: nil, nowMs: nowMs, into: &effects)
                return
            }
            if seq <= slot.seen {
                // Drop stale sequence numbers.
                return
            }
            if ack > slot.sent || !CaptureStateWireName.isValid(capture) {
                removeLink(id: id, byeReason: nil, ticketReply: nil, nowMs: nowMs, into: &effects)
                return
            }

            // Terminal capture closes link.
            if CaptureStateWireName.isTerminal(capture) {
                removeLink(id: id, byeReason: "close", ticketReply: nil, nowMs: nowMs, into: &effects)
                return
            }

            let prevCapture = slot.capture
            let prevPhase = slot.phase
            let prevMuted = slot.muted
            let prevMuteRev = slot.muteRevision
            let wasSelected = isSelectedForHealth(slot, isActive: isActive)

            // Store seq, ack, mute, muteRev, capture first.
            slot.seen = seq
            lastEchoableSeq[id] = seq
            slot.ack = ack
            slot.muted = muted
            slot.muteRevision = muteRev
            slot.capture = capture

            // confirm pending remote mute request when iPad's state reports a newer
            // revision matching `desiredMuted`, OR clear an unmute request that iPad refused/superseded
            // with a newer revision still `muted == true` (iPad wins).
            if isActive {
                if let pending = pendingMuteRequest, pending.linkID == id {
                    let confirmedDesired = (muted == pending.desiredMuted) && (muteRev > pending.baseMuteRevision)
                    let unmuteRefusedByNewerIPadRev = (!pending.desiredMuted && muted && muteRev > pending.baseMuteRevision)
                    if confirmedDesired || unmuteRefusedByNewerIPadRev {
                        pendingMuteRequest = nil
                        lastMuteError = nil
                        state.cancel(kind: .muteConfirm, link: id, into: &effects)
                    }
                } else if prevMuted != muted || prevMuteRev != muteRev {
                    lastMuteError = nil
                }
            }

            // A verified snapshot clears any control-delayed / mute-unconfirmed state and rearms
            // the 3000 ms sender deadline. Only verified snapshots establish paused-selection proof.
            if slot.isVerified && slot.monitoring {
                let wasControlDelayed = (controlDelayedLinks.remove(id) != nil)
                muteUnconfirmedLinks.remove(id)
                slot.lastSnapshot = nowMs
                lastVerifiedStateSeqByLink[id] = seq
                if CaptureStateWireName.isKnownPause(capture) {
                    verifiedPauseProofAt[id] = nowMs
                } else {
                    verifiedPauseProofAt.removeValue(forKey: id)
                }
                if isActive { state.active = slot } else { state.staged = slot }
                if wasControlDelayed && isActive {
                    clearControlDelayedMessageIfPresent()
                }
                state.arm(
                    kind: .sender,
                    link: id,
                    delayMs: Timing.receiverSenderDeadlineMs,
                    nowMs: nowMs,
                    into: &effects
                )
            } else {
                slot.lastSnapshot = nil
                verifiedPauseProofAt.removeValue(forKey: id)
                if isActive { state.active = slot } else { state.staged = slot }
            }

            if CaptureStateWireName.isKnownPause(capture) {
                // Known pause cancels audio deadline and silences route immediately on change to paused.
                state.cancel(kind: .audio, link: id, into: &effects)
                if routedLinkID == id {
                    effects.append(.route(from: id, to: nil))
                    routedLinkID = nil
                }
                slot.baseline = slot.rx
                if isActive { state.active = slot } else { state.staged = slot }

                evaluatePausedSelection(id: id, isActive: isActive, nowMs: nowMs, into: &effects)

                // if an unqualified pause (e.g. unverified while control is delayed)
                // cancelled .audio leaving no liveness watchdog on active A, stall A with one 60 s .drop deadline.
                if isActive {
                    if var activeNow = state.active, activeNow.id == id {
                        let nowSelected = isSelectedForHealth(activeNow, isActive: true)
                        if !nowSelected && activeNow.chosen {
                            activeNow.chosen = false
                        }
                        if wasSelected && !nowSelected && activeNow.channel && activeNow.committed && activeNow.monitoring {
                            sendHealth(on: &activeNow, isSelected: false, nowMs: nowMs, into: &effects)
                        }
                        state.active = activeNow
                    }
                    ensureActiveHasRemovalAlarm(nowMs: nowMs, into: &effects)
                }
                return
            }

            // Running capture.
            if prevCapture != CaptureStateWireName.runningName {
                // First running or resumption enters verifying with new rx baseline and audio deadline 1500 ms.
                slot.baseline = slot.rx
                if prevPhase != .stalled {
                    slot.phase = .verifying
                    slot.chosen = false
                }
                // when a selected paused incumbent becomes unselected on returning
                // to running, publish health(selected: false) immediately while keeping the periodic cadence intact.
                if isActive && wasSelected && !isSelectedForHealth(slot, isActive: true)
                    && slot.channel && slot.committed && slot.monitoring
                {
                    sendHealth(on: &slot, isSelected: false, nowMs: nowMs, into: &effects)
                }
                if isActive { state.active = slot } else { state.staged = slot }

                if slot.monitoring {
                    state.arm(
                        kind: .audio,
                        link: id,
                        delayMs: Timing.receiverAudioDeadlineMs,
                        nowMs: nowMs,
                        into: &effects
                    )
                }
            } else if prevPhase == .stalled {
                // Resumed running snapshot after a stall: require subsequent audio and never clear drop by itself.
                slot.baseline = slot.rx
                if isActive { state.active = slot } else { state.staged = slot }
            }
            // Repeated running while not stalled never extends audio deadline.

        case let .bye(seq, _):
            if seq == 0 {
                removeLink(id: id, byeReason: nil, ticketReply: nil, nowMs: nowMs, into: &effects)
                return
            }
            if seq <= slot.seen {
                return
            }
            slot.seen = seq
            if isActive { state.active = slot } else { state.staged = slot }
            removeLink(id: id, byeReason: nil, ticketReply: nil, nowMs: nowMs, into: &effects)

        case let .ping(seq, ns):
            if seq == 0 {
                removeLink(id: id, byeReason: nil, ticketReply: nil, nowMs: nowMs, into: &effects)
                return
            }
            if seq <= slot.seen {
                return
            }
            slot.seen = seq
            slot.sent &+= 1
            let replySeq = slot.sent
            if isActive { state.active = slot } else { state.staged = slot }
            effects.append(.link(epoch: state.epoch, id: id, .send(.pong(seq: replySeq, ns: ns))))

        case .health, .pong, .muteRequest:
            // Wrong direction on Receiver -> close link.
            removeLink(id: id, byeReason: nil, ticketReply: nil, nowMs: nowMs, into: &effects)
        }
    }

    // MARK: - Remote Mute Request

    private mutating func handleRequestMute(
        _ desiredMuted: Bool,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard canRequestMute(desiredMuted: desiredMuted), var active = state.active else { return }

        if let pending = pendingMuteRequest, pending.linkID == active.id {
            if pending.desiredMuted == desiredMuted {
                return
            }
        } else if !desiredMuted && !active.muted && !isMuteStateUnknown(at: nowMs) {
            lastMuteError = nil
            return
        }

        let nextReqID = (lastSentMuteRequestID[active.id] ?? 0) &+ 1
        guard nextReqID >= 1 else { return }
        lastSentMuteRequestID[active.id] = nextReqID

        let observedMuteRev = active.muteRevision
        active.sent &+= 1
        let seq = active.sent
        state.active = active

        lastMuteError = nil
        pendingMuteRequest = ReceiverPendingMuteRequest(
            linkID: active.id,
            requestID: nextReqID,
            desiredMuted: desiredMuted,
            baseMuteRevision: observedMuteRev,
            requestedAtMs: nowMs
        )

        effects.append(
            .link(
                epoch: state.epoch,
                id: active.id,
                .send(.muteRequest(seq: seq, id: nextReqID, muted: desiredMuted, muteRev: observedMuteRev))
            )
        )
        state.arm(
            kind: .muteConfirm,
            link: active.id,
            delayMs: Timing.receiverMuteConfirmTimeoutMs,
            nowMs: nowMs,
            into: &effects
        )
    }

    private mutating func clearPendingMuteIfNeeded(for linkID: UUID, into effects: inout [Effect]) {
        if pendingMuteRequest?.linkID == linkID {
            pendingMuteRequest = nil
            state.cancel(kind: .muteConfirm, link: linkID, into: &effects)
        }
    }

    private mutating func evaluatePausedSelection(
        id: UUID,
        isActive: Bool,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard var slot = isActive ? state.active : state.staged,
              slot.id == id,
              slot.committed,
              slot.monitoring,
              slot.isVerified,
              slot.revision == state.revision,
              !controlDelayedLinks.contains(id),
              let capture = slot.capture,
              CaptureStateWireName.isKnownPause(capture),
              let proofAt = verifiedPauseProofAt[id],
              nowMs >= proofAt,
              (nowMs - proofAt) < Timing.receiverSnapshotMaxAgeMs,
              isSnapshotCurrent(slot, nowMs: nowMs)
        else {
            return
        }

        if isActive {
            // Existing A paused stays selected; cancel drop on live pause.
            let wasStalled = (slot.phase == .stalled)
            let wasNotChosen = !slot.chosen
            slot.phase = .paused
            slot.chosen = true
            slot.stalledSince = nil
            activeStallCause = nil
            clearDiagnosticMessageIfPresent()
            state.cancel(kind: .drop, link: id, into: &effects)
            state.active = slot

            // If B is staged and A has a live return path, A wins and discards B.
            if state.staged != nil && isLiveReturnPath(slot, nowMs: nowMs) {
                discardStagedBecauseActiveWon(nowMs: nowMs, into: &effects)
                if var updatedActive = state.active, updatedActive.channel && updatedActive.committed {
                    sendHealth(on: &updatedActive, isSelected: isSelectedForHealth(updatedActive, isActive: true), nowMs: nowMs, into: &effects)
                    state.active = updatedActive
                }
            } else if wasStalled || wasNotChosen {
                if var updatedActive = state.active, updatedActive.channel && updatedActive.committed {
                    sendHealth(on: &updatedActive, isSelected: isSelectedForHealth(updatedActive, isActive: true), nowMs: nowMs, into: &effects)
                    state.active = updatedActive
                }
            }
        } else {
            // Staged B paused: with no A select B paused; keep B waiting if A exists.
            if state.active == nil {
                state.cancel(kind: .verify, link: id, into: &effects)
                slot.phase = .paused
                slot.chosen = true
                slot.stalledSince = nil
                lastMuteError = nil
                state.active = slot
                state.staged = nil
                state.peer = slot.peer
                if var newActive = state.active, newActive.channel && newActive.committed {
                    sendHealth(on: &newActive, isSelected: true, nowMs: nowMs, into: &effects)
                    state.active = newActive
                }
            } else {
                slot.phase = .paused
                state.staged = slot
            }
        }
    }

    private mutating func handlePackets(
        id: UUID,
        rxCount: UInt64,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        let isActive = (state.active?.id == id)
        guard var slot = isActive ? state.active : state.staged, slot.id == id else { return }
        guard slot.committed else { return }
        guard rxCount >= slot.rx else { return }

        let prevBaseline = slot.baseline
        let countIncreased = rxCount > slot.rx
        slot.rx = rxCount
        if countIncreased {
            slot.lastAudio = nowMs
        }

        // while verified and monitoring with last snapshot running (under active revision),
        // audio packets alone decide the route without waiting for a new snapshot.
        guard slot.isVerified,
              slot.monitoring,
              slot.capture == CaptureStateWireName.runningName,
              slot.revision == state.revision
        else {
            slot.baseline = rxCount
            if isActive { state.active = slot } else { state.staged = slot }
            return
        }

        guard rxCount > prevBaseline else {
            if isActive { state.active = slot } else { state.staged = slot }
            return
        }

        // Advancing beyond baseline resets audio deadline (1500 ms) and qualifies for selection.
        slot.baseline = rxCount
        slot.lastAudio = nowMs
        state.arm(
            kind: .audio,
            link: id,
            delayMs: Timing.receiverAudioDeadlineMs,
            nowMs: nowMs,
            into: &effects
        )

        if !isActive {
            // B wins: atomically route B alone, make it A, cancel verify/drop, close prior A, send selected health.
            state.cancel(kind: .verify, link: id, into: &effects)
            let priorA = state.active

            let previousRoute = routedLinkID
            if previousRoute != id {
                effects.append(.route(from: previousRoute, to: id))
                routedLinkID = id
            }

            slot.phase = .receiving
            slot.chosen = true
            slot.stalledSince = nil
            activeStallCause = nil
            lastMuteError = nil
            clearDiagnosticMessageIfPresent()
            if controlDelayedLinks.contains(id) && state.message == nil {
                state.message = Self.controlDelayedMessage
                effects.append(.notify(Self.controlDelayedMessage))
            }
            state.active = slot
            state.staged = nil
            state.peer = slot.peer

            if let oldA = priorA {
                closeLinkResources(oldA, epoch: state.epoch, byeReason: "close", ticketReply: nil, into: &effects)
            }

            // Health marked selected on B follows the atomic route switch.
            if var newActive = state.active, newActive.channel && newActive.committed {
                sendHealth(on: &newActive, isSelected: true, nowMs: nowMs, into: &effects)
                state.active = newActive
            }
        } else {
            // Active A advances.
            let wasNotReceiving = (slot.phase != .receiving)
            let wasNotChosen = !slot.chosen
            slot.phase = .receiving
            slot.chosen = true
            slot.stalledSince = nil
            activeStallCause = nil
            clearStallMessageIfPresent()
            if wasNotReceiving && controlDelayedLinks.contains(id) && state.message == nil {
                state.message = Self.controlDelayedMessage
                effects.append(.notify(Self.controlDelayedMessage))
            }
            state.cancel(kind: .drop, link: id, into: &effects)
            state.active = slot
            state.peer = slot.peer

            // A stale acknowledgement never prevents continued local playout.
            if routedLinkID != id {
                effects.append(.route(from: routedLinkID, to: id))
                routedLinkID = id
            }

            var activeWonRace = false
            if state.staged != nil && isLiveReturnPath(slot, nowMs: nowMs) {
                discardStagedBecauseActiveWon(nowMs: nowMs, into: &effects)
                activeWonRace = true
            }

            if (wasNotReceiving || wasNotChosen || activeWonRace),
               var updatedActive = state.active,
               updatedActive.channel && updatedActive.committed
            {
                sendHealth(on: &updatedActive, isSelected: isSelectedForHealth(updatedActive, isActive: true), nowMs: nowMs, into: &effects)
                state.active = updatedActive
            }
        }
    }

    private mutating func discardStagedBecauseActiveWon(nowMs: UInt64, into effects: inout [Effect]) {
        guard let staged = state.staged else { return }
        let ticketReply: Reply? = (staged.phase == .answering && staged.ticket != nil) ? .close : nil
        removeLink(id: staged.id, byeReason: "close", ticketReply: ticketReply, nowMs: nowMs, into: &effects)
    }

    private func isSnapshotCurrent(_ slot: Slot, nowMs: UInt64) -> Bool {
        guard let lastSnapshot = slot.lastSnapshot, nowMs >= lastSnapshot else { return false }
        // A snapshot is current for less than 3000 ms from receipt.
        return (nowMs - lastSnapshot) < Timing.receiverSnapshotMaxAgeMs
    }

    private func isLiveReturnPath(_ slot: Slot, nowMs: UInt64) -> Bool {
        slot.isFreshAck(slot.ack, nowMs: nowMs, maxAgeMs: Timing.receiverRaceHealthAckMaxAgeMs)
    }

    // MARK: - Output Lifecycle & Cleanup

    private mutating func onFirstCommittedLink(nowMs: UInt64, into effects: inout [Effect]) {
        state.cancel(kind: .outputStop, link: nil, into: &effects)
        if state.output != .running && !outputOpenInFlight {
            requestOutputOpen(nowMs: nowMs, into: &effects)
        }
    }

    private mutating func requestOutputOpen(nowMs: UInt64, into effects: inout [Effect]) {
        guard !state.asleep, hasCommittedLinks, state.output != .running, !outputOpenInFlight else {
            return
        }
        state.cancel(kind: .outputStop, link: nil, into: &effects)
        state.cancel(kind: .outputRetry, link: nil, into: &effects)
        state.outputToken &+= 1
        state.output = .starting
        outputOpenInFlight = true
        effects.append(.output(token: state.outputToken, run: true))
    }

    private mutating func retryOutputOpenIfNeeded(nowMs: UInt64, into effects: inout [Effect]) {
        guard !state.asleep else { return }
        guard hasCommittedLinks, state.output != .running, !outputOpenInFlight else {
            if !hasCommittedLinks || state.output == .running {
                state.cancel(kind: .outputRetry, link: nil, into: &effects)
            }
            return
        }
        requestOutputOpen(nowMs: nowMs, into: &effects)
    }

    private mutating func handleBlackHolePresent(
        _ present: Bool,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        state.blackHolePresent = present
        guard !state.asleep else { return }

        if hasCommittedLinks {
            if present {
                retryOutputOpenIfNeeded(nowMs: nowMs, into: &effects)
            }
            // When committed links exist and present == false, the output unit driver owns
            // active completions; do not manufacture an .output completion here.
            return
        }

        // Idle observation: update stored idle state only; never schedule retries or open output.
        if !present {
            if state.output != .running {
                state.output = .deviceMissing
            }
        } else if state.output == .deviceMissing {
            state.output = .stopped
        }
    }

    private mutating func handleOutput(
        token: UInt64,
        newOutputState: OutputState,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard !state.asleep, token == state.outputToken else { return }

        if newOutputState == .running {
            state.blackHolePresent = true
        }

        // Store first (preserving known missing idle presence across async stop completion).
        if newOutputState == .stopped && !hasCommittedLinks && state.blackHolePresent == false {
            state.output = .deviceMissing
        } else {
            state.output = newOutputState
        }

        switch newOutputState {
        case .starting:
            outputOpenInFlight = true

        case .running:
            outputOpenInFlight = false
            state.cancel(kind: .outputRetry, link: nil, into: &effects)
            sendHealthToCommittedLinks(nowMs: nowMs, into: &effects)

        case .deviceMissing, .failed, .stopped:
            outputOpenInFlight = false
            if hasCommittedLinks {
                sendHealthToCommittedLinks(nowMs: nowMs, into: &effects)
                state.armIfNotArmed(
                    kind: .outputRetry,
                    link: nil,
                    delayMs: Timing.receiverOutputRetryDelayMs,
                    nowMs: nowMs,
                    into: &effects
                )
            }
            // Idle output observation updates stored state only and cannot schedule a retry.
        }
    }

    // MARK: - Link Removal & Common Cleanup

    private mutating func handleClosed(
        id: UUID,
        failure: SignalFailure,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        if failure == .boundaryViolation {
            state.violations += 1
            let msg = "Network boundary violation"
            state.message = msg
            effects.append(.notify(msg))
        }
        let isStagedAnswering = (state.staged?.id == id && state.staged?.phase == .answering && state.staged?.ticket != nil)
        let ticketReply: Reply? = isStagedAnswering ? replyForFailure(failure) : nil
        removeLink(id: id, byeReason: nil, ticketReply: ticketReply, nowMs: nowMs, into: &effects)
    }

    private mutating func removeLink(
        id: UUID,
        byeReason: String?,
        ticketReply: Reply?,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        let hadCommittedBefore = hasCommittedLinks
        let removingActive: Bool
        let removed: Slot

        if let active = state.active, active.id == id {
            removingActive = true
            removed = active
            state.active = nil
        } else if let staged = state.staged, staged.id == id {
            removingActive = false
            removed = staged
            state.staged = nil
        } else {
            return
        }

        if routedLinkID == id {
            effects.append(.route(from: id, to: nil))
            routedLinkID = nil
        }

        closeLinkResources(removed, epoch: state.epoch, byeReason: byeReason, ticketReply: ticketReply, into: &effects)

        if removingActive {
            activeStallCause = nil
            lastMuteError = nil
            clearDiagnosticMessageIfPresent()
        }

        // On A removal reevaluate paused B.
        if removingActive, let staged = state.staged {
            evaluatePausedSelection(id: staged.id, isActive: false, nowMs: nowMs, into: &effects)
        }

        if state.active == nil {
            state.peer = nil
        }

        // Common cleanup on last committed link lost.
        if hadCommittedBefore && !hasCommittedLinks {
            state.cancel(kind: .outputRetry, link: nil, into: &effects)

            let stoppedOutputNow = outputOpenInFlight
            if outputOpenInFlight {
                // Invalidate pending open so stale completion cannot start a stopped device.
                state.outputToken &+= 1
                outputOpenInFlight = false
                state.output = (state.blackHolePresent == false) ? .deviceMissing : .stopped
                effects.append(.output(token: state.outputToken, run: false))
            }

            if let routed = routedLinkID {
                effects.append(.route(from: routed, to: nil))
                routedLinkID = nil
            }

            if !stoppedOutputNow && !state.asleep && state.output != .stopped {
                state.armIfNotArmed(
                    kind: .outputStop,
                    link: nil,
                    delayMs: Timing.receiverOutputStopDelayMs,
                    nowMs: nowMs,
                    into: &effects
                )
            }
        }
    }

    private mutating func closeLinkResources(
        _ slot: Slot,
        epoch targetEpoch: UInt64,
        byeReason: String?,
        ticketReply: Reply?,
        into effects: inout [Effect]
    ) {
        if let ticketReply, let ticket = slot.ticket {
            effects.append(.reply(id: slot.id, ticket: ticket, ticketReply))
        }

        state.cancelAll(forLink: slot.id, epoch: targetEpoch, into: &effects)

        if let byeReason, slot.channel && slot.committed {
            let nextSeq = slot.sent &+ 1
            effects.append(.link(epoch: targetEpoch, id: slot.id, .send(.bye(seq: nextSeq, reason: byeReason))))
        }

        effects.append(.link(epoch: targetEpoch, id: slot.id, .close))
        lastEchoableSeq.removeValue(forKey: slot.id)
        lastVerifiedStateSeqByLink.removeValue(forKey: slot.id)
        lastSentMuteRequestID.removeValue(forKey: slot.id)
        if pendingMuteRequest?.linkID == slot.id {
            pendingMuteRequest = nil
        }
        controlDelayedLinks.remove(slot.id)
        muteUnconfirmedLinks.remove(slot.id)
        answerDispatchedLinks.remove(slot.id)
        everVerifiedLinks.remove(slot.id)
        verifiedPauseProofAt.removeValue(forKey: slot.id)
    }

    // MARK: - Timers

    private mutating func handleFired(
        epoch eventEpoch: UInt64,
        alarm: Alarm,
        nowMs: UInt64,
        into effects: inout [Effect]
    ) {
        guard eventEpoch == state.epoch, !state.asleep else { return }
        guard state.alarms.contains(alarm) else { return }

        guard isTimerGuardSatisfied(alarm) else {
            state.alarms.remove(alarm)
            return
        }

        // Rearm early wakes for the remainder of the original deadline.
        if nowMs < alarm.dueMs {
            state.rearmEarlyWake(alarm, nowMs: nowMs, into: &effects)
            return
        }

        state.alarms.remove(alarm)

        switch alarm.kind {
        case .recheck:
            reconcileListener(nowMs: nowMs, into: &effects)

        case .answer:
            guard let id = alarm.link, let staged = state.staged, staged.id == id else { return }
            let reply: Reply? = staged.ticket != nil ? .internalError : nil
            removeLink(id: id, byeReason: nil, ticketReply: reply, nowMs: nowMs, into: &effects)

        case .verify:
            guard let id = alarm.link, state.staged?.id == id else { return }
            removeLink(id: id, byeReason: "close", ticketReply: nil, nowMs: nowMs, into: &effects)

        case .health:
            guard let id = alarm.link else { return }
            if var active = state.active, active.id == id {
                sendHealth(on: &active, isSelected: isSelectedForHealth(active, isActive: true), nowMs: nowMs, into: &effects)
                state.active = active
            } else if var staged = state.staged, staged.id == id {
                sendHealth(on: &staged, isSelected: false, nowMs: nowMs, into: &effects)
                state.staged = staged
            } else {
                return
            }
            // Periodic work rearms from now without catch-up.
            state.arm(
                kind: .health,
                link: id,
                delayMs: Timing.receiverHealthIntervalMs,
                nowMs: nowMs,
                into: &effects
            )

        case .sender:
            guard let id = alarm.link else { return }
            if let staged = state.staged, staged.id == id {
                // while verified and last snapshot says running, late control only
                // marks control delayed; .audio (1500 ms) and .verify (5000 ms) still watch the link.
                if staged.isVerified && staged.capture == CaptureStateWireName.runningName {
                    controlDelayedLinks.insert(id)
                } else {
                    removeLink(id: id, byeReason: "close", ticketReply: nil, nowMs: nowMs, into: &effects)
                }
            } else if var active = state.active, active.id == id {
                if active.isVerified && active.capture == CaptureStateWireName.runningName {
                    // late control never silences a verified running link.
                    // Mark control delayed (impaired connection); keep route, selection, and no drop timer.
                    let newlyDelayed = controlDelayedLinks.insert(id).inserted
                    if active.phase != .stalled && newlyDelayed {
                        state.message = Self.controlDelayedMessage
                        effects.append(.notify(Self.controlDelayedMessage))
                    }
                } else {
                    // Known pause or loss of verification keeps existing stall rules.
                    let wasSelected = isSelectedForHealth(active, isActive: true)
                    active.phase = .stalled
                    active.chosen = false
                    if active.stalledSince == nil {
                        active.stalledSince = nowMs
                    }
                    if activeStallCause == nil {
                        activeStallCause = .missingControl
                    }
                    active.lastSnapshot = nil
                    verifiedPauseProofAt.removeValue(forKey: id)
                    controlDelayedLinks.insert(id)
                    state.message = Self.missingControlMessage
                    effects.append(.notify(Self.missingControlMessage))
                    if routedLinkID == id {
                        effects.append(.route(from: id, to: nil))
                        routedLinkID = nil
                    }
                    if wasSelected && active.channel && active.committed && active.monitoring {
                        sendHealth(on: &active, isSelected: false, nowMs: nowMs, into: &effects)
                    }
                    state.active = active
                    clearPendingMuteIfNeeded(for: id, into: &effects)

                    state.armIfNotArmed(
                        kind: .drop,
                        link: id,
                        delayMs: Timing.receiverDropTimeoutMs,
                        nowMs: nowMs,
                        into: &effects
                    )
                }
            }

        case .audio:
            guard let id = alarm.link else { return }
            if state.staged?.id == id {
                // B fails on audio deadline.
                removeLink(id: id, byeReason: "close", ticketReply: nil, nowMs: nowMs, into: &effects)
            } else if var active = state.active, active.id == id {
                // Missing audio (1500 ms) still silences, clears selection, and still arms drop 60 s once.
                let wasSelected = isSelectedForHealth(active, isActive: true)
                active.phase = .stalled
                active.chosen = false
                if active.stalledSince == nil {
                    active.stalledSince = nowMs
                }
                if activeStallCause == nil {
                    activeStallCause = .missingAudio
                }
                active.baseline = active.rx
                state.message = Self.missingAudioMessage
                effects.append(.notify(Self.missingAudioMessage))
                if routedLinkID == id {
                    effects.append(.route(from: id, to: nil))
                    routedLinkID = nil
                }
                if wasSelected && active.channel && active.committed && active.monitoring {
                    sendHealth(on: &active, isSelected: false, nowMs: nowMs, into: &effects)
                }
                state.active = active
                clearPendingMuteIfNeeded(for: id, into: &effects)

                state.armIfNotArmed(
                    kind: .drop,
                    link: id,
                    delayMs: Timing.receiverDropTimeoutMs,
                    nowMs: nowMs,
                    into: &effects
                )
            }

        case .drop:
            guard let id = alarm.link, state.active?.id == id else { return }
            removeLink(id: id, byeReason: "close", ticketReply: nil, nowMs: nowMs, into: &effects)

        case .muteConfirm:
            guard let id = alarm.link,
                  let pending = pendingMuteRequest,
                  pending.linkID == id,
                  state.active?.id == id
            else {
                return
            }
            pendingMuteRequest = nil
            muteUnconfirmedLinks.insert(id)
            let err = ReceiverMuteError.timedOut(desiredMuted: pending.desiredMuted)
            lastMuteError = err
            effects.append(.notify(err.displayText))

        case .outputRetry:
            retryOutputOpenIfNeeded(nowMs: nowMs, into: &effects)

        case .outputStop:
            guard !hasCommittedLinks else { return }
            state.outputToken &+= 1
            outputOpenInFlight = false
            state.output = (state.blackHolePresent == false) ? .deviceMissing : .stopped
            effects.append(.output(token: state.outputToken, run: false))

        case .retry, .open, .negotiation, .snapshot, .report:
            break
        }
    }

    private func isTimerGuardSatisfied(_ alarm: Alarm) -> Bool {
        guard !state.asleep else { return false }

        switch alarm.kind {
        case .recheck:
            return alarm.link == nil

        case .answer:
            guard let id = alarm.link, let staged = state.staged else { return false }
            return staged.id == id && staged.phase == .answering

        case .verify:
            guard let id = alarm.link, let staged = state.staged else { return false }
            return staged.id == id && staged.committed

        case .health:
            guard let id = alarm.link, let slot = slot(for: id) else { return false }
            return slot.channel && slot.committed && slot.monitoring

        case .sender:
            guard let id = alarm.link, let slot = slot(for: id) else { return false }
            return slot.monitoring

        case .audio:
            guard let id = alarm.link, let slot = slot(for: id) else { return false }
            return slot.monitoring && slot.capture == CaptureStateWireName.runningName

        case .drop:
            guard let id = alarm.link, let active = state.active else { return false }
            return active.id == id && active.phase == .stalled

        case .muteConfirm:
            guard let id = alarm.link,
                  let active = state.active,
                  active.id == id,
                  let pending = pendingMuteRequest,
                  pending.linkID == id
            else {
                return false
            }
            return active.phase != .stalled

        case .outputRetry:
            return alarm.link == nil && hasCommittedLinks && state.output != .running

        case .outputStop:
            return alarm.link == nil && !hasCommittedLinks

        case .retry, .open, .negotiation, .snapshot, .report:
            return false
        }
    }

    private func slot(for id: UUID) -> Slot? {
        if let active = state.active, active.id == id { return active }
        if let staged = state.staged, staged.id == id { return staged }
        return nil
    }

    private mutating func ensureActiveHasRemovalAlarm(nowMs: UInt64, into effects: inout [Effect]) {
        guard var active = state.active else { return }
        switch active.phase {
        case .receiving:
            return
        case .paused:
            return
        case .stalled:
            state.armIfNotArmed(
                kind: .drop,
                link: active.id,
                delayMs: Timing.receiverDropTimeoutMs,
                nowMs: nowMs,
                into: &effects
            )
            return
        case .verifying:
            let hasEffectiveAudio = active.monitoring
                && active.capture == CaptureStateWireName.runningName
                && state.hasAlarm(kind: .audio, link: active.id)
            let hasEffectiveSender = active.monitoring
                && !(active.isVerified && active.capture == CaptureStateWireName.runningName)
                && state.hasAlarm(kind: .sender, link: active.id)
            guard !hasEffectiveAudio && !hasEffectiveSender else { return }

            let wasSelected = isSelectedForHealth(active, isActive: true)
            active.phase = .stalled
            active.chosen = false
            if active.stalledSince == nil {
                active.stalledSince = nowMs
            }
            if activeStallCause == nil {
                activeStallCause = .missingControl
            }
            state.message = Self.missingControlMessage
            effects.append(.notify(Self.missingControlMessage))
            if routedLinkID == active.id {
                effects.append(.route(from: active.id, to: nil))
                routedLinkID = nil
            }
            if wasSelected && active.channel && active.committed && active.monitoring {
                sendHealth(on: &active, isSelected: false, nowMs: nowMs, into: &effects)
            }
            state.active = active
            clearPendingMuteIfNeeded(for: active.id, into: &effects)
            state.armIfNotArmed(
                kind: .drop,
                link: active.id,
                delayMs: Timing.receiverDropTimeoutMs,
                nowMs: nowMs,
                into: &effects
            )
        default:
            return
        }
    }

    private mutating func clearStallMessageIfPresent() {
        if state.message == Self.missingControlMessage || state.message == Self.missingAudioMessage {
            state.message = nil
        }
    }

    private mutating func clearControlDelayedMessageIfPresent() {
        if state.message == Self.controlDelayedMessage {
            state.message = nil
        }
    }

    private mutating func clearDiagnosticMessageIfPresent() {
        if state.message == Self.missingControlMessage
            || state.message == Self.missingAudioMessage
            || state.message == Self.controlDelayedMessage
        {
            state.message = nil
        }
    }

    private func replyForFailure(_ failure: SignalFailure) -> Reply {
        switch failure {
        case .noCandidate:
            .noCandidate
        case .cancelled:
            .close
        case .busy:
            .busy
        case .notRecognised:
            .notRecognised
        case .plainBusy, .plainVersion, .badTag, .malformed, .timeout, .unavailable, .internalError, .boundaryViolation:
            .internalError
        }
    }
}
