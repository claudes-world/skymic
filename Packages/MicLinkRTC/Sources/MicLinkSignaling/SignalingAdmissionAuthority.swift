// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import os

/// Exact bound Tailscale network target owned by the admission authority.
public struct SignalingBoundTarget: Equatable, Sendable {
    public let address: String
    public let interfaceName: String
    public let interfaceIndex: UInt32
    public let port: UInt16

    public init(address: String, interfaceName: String, interfaceIndex: UInt32, port: UInt16) {
        self.address = address
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.port = port
    }
}

/// Revocable admission token proving an open exchange is authorized by the admission authority.
/// Only minted internally by an active authority-backed admission check.
public struct ExchangeAdmissionToken: Equatable, Hashable, Sendable {
    public let exchangeID: UUID
    public let tokenID: UUID
    public let listenerGeneration: UInt64

    internal init(exchangeID: UUID, tokenID: UUID, listenerGeneration: UInt64) {
        self.exchangeID = exchangeID
        self.tokenID = tokenID
        self.listenerGeneration = listenerGeneration
    }
}

/// Verified metadata delivered to the Receiver's synchronous commit closure inside the
/// serialized Answer commit step on the admission authority.
public struct AnswerCommitContext: Equatable, Sendable {
    public let exchangeID: UUID
    public let linkID: UUID
    public let ticket: UUID
    public let session: UUID
    public let revision: UUID
    public let boundary: LinkBoundary

    public init(
        exchangeID: UUID,
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        revision: UUID,
        boundary: LinkBoundary
    ) {
        self.exchangeID = exchangeID
        self.linkID = linkID
        self.ticket = ticket
        self.session = session
        self.revision = revision
        self.boundary = boundary
    }
}

/// Non-Answer replies permitted without a Receiver Answer commit closure.
/// Every Answer MUST go through `commitAnswer(..., commit:)` with an explicit commit closure.
public enum NonAnswerReply: Equatable, Sendable {
    case busy
    case noCandidate
    case internalError
    case notRecognised
    case close

    public init?(_ reply: Reply) {
        switch reply {
        case .answer:
            return nil
        case .busy:
            self = .busy
        case .noCandidate:
            self = .noCandidate
        case .internalError:
            self = .internalError
        case .notRecognised:
            self = .notRecognised
        case .close:
            self = .close
        }
    }

    public var asReply: Reply {
        switch self {
        case .busy: return .busy
        case .noCandidate: return .noCandidate
        case .internalError: return .internalError
        case .notRecognised: return .notRecognised
        case .close: return .close
        }
    }
}

/// Decision returned by the Receiver's synchronous commit closure inside the serialized Answer commit step.
public enum AnswerCommitDecision: Equatable, Sendable {
    /// Receiver committed staged link B as verifying; enqueue the signed Answer in the same serialized step.
    case commit
    /// Receiver refused the commit (e.g. asleep, stale slot, duplicate session);
    /// send `reply` (strictly non-Answer) instead of Answer and fail with `failure`.
    case refuse(reply: NonAnswerReply, failure: SignalFailure)
}

/// Exchange kind tracked on the admission authority (`pairing` or `session`).
public enum SignalingExchangeKind: Equatable, Sendable {
    case pairing
    case session
}

/// Safe read-only credential metadata snapshot (never exposes raw pairing keys or mutable `PairingStore`).
public struct CredentialSummary: Equatable, Sendable {
    public let activeRevision: UUID?
    public let activePeerID: DeviceID?
    public let activePeerName: String?
    public let pendingRevision: UUID?
    public let pendingExpiry: Date?

    public init(
        activeRevision: UUID?,
        activePeerID: DeviceID?,
        activePeerName: String?,
        pendingRevision: UUID?,
        pendingExpiry: Date?
    ) {
        self.activeRevision = activeRevision
        self.activePeerID = activePeerID
        self.activePeerName = activePeerName
        self.pendingRevision = pendingRevision
        self.pendingExpiry = pendingExpiry
    }
}

/// Lock-protected disconnect-watch handoff state shared between the connection watch callback
/// and the admission authority when promoting a session exchange to a held Offer ticket.
public final class SignalingOfferWatchState: Sendable {
    private struct State {
        var disconnectReason: SignalFailure?
        var ticket: UUID?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var disconnectReason: SignalFailure? {
        state.withLock { $0.disconnectReason }
    }

    public func recordDisconnect(_ reason: SignalFailure) -> UUID? {
        state.withLock { s in
            if s.disconnectReason == nil {
                s.disconnectReason = reason
            }
            return s.ticket
        }
    }

    /// Atomically verifies no disconnect fired yet and binds `ticket`; returns the prior disconnect reason if already disconnected.
    public func bindTicketIfLive(_ ticket: UUID) -> SignalFailure? {
        state.withLock { s in
            if let reason = s.disconnectReason {
                return reason
            }
            s.ticket = ticket
            return nil
        }
    }
}

internal typealias ExchangeKind = SignalingExchangeKind
internal typealias OfferWatchStateBox = SignalingOfferWatchState

internal struct AdmissionAuthorityListenerHooks: Sendable {
    let onOffer: (@Sendable (
        _ linkID: UUID,
        _ ticket: UUID,
        _ peer: DeviceID,
        _ revision: UUID,
        _ session: UUID,
        _ boundary: LinkBoundary,
        _ sdp: Data
    ) -> Void)?
    let onTicketCancelled: (@Sendable (_ linkID: UUID, _ ticket: UUID) -> Void)?
    let onReplied: (@Sendable (_ linkID: UUID, _ ticket: UUID, _ result: Result<Void, SignalFailure>) -> Void)?
    let onConnectionReleased: @Sendable (_ connectionID: UUID) -> Void
    let onEvictConnection: @Sendable (_ connectionID: UUID) -> Void
    let onAuthorityStopped: (@Sendable (_ stoppedGeneration: UInt64) -> Void)?

    init(
        onOffer: (@Sendable (UUID, UUID, DeviceID, UUID, UUID, LinkBoundary, Data) -> Void)? = nil,
        onTicketCancelled: (@Sendable (UUID, UUID) -> Void)? = nil,
        onReplied: (@Sendable (UUID, UUID, Result<Void, SignalFailure>) -> Void)? = nil,
        onConnectionReleased: @escaping @Sendable (UUID) -> Void,
        onEvictConnection: @escaping @Sendable (UUID) -> Void,
        onAuthorityStopped: (@Sendable (UInt64) -> Void)? = nil
    ) {
        self.onOffer = onOffer
        self.onTicketCancelled = onTicketCancelled
        self.onReplied = onReplied
        self.onConnectionReleased = onConnectionReleased
        self.onEvictConnection = onEvictConnection
        self.onAuthorityStopped = onAuthorityStopped
    }
}

internal enum AdmissionIdentityInstallOutcome: Sendable {
    case installed(identity: TailscaleIdentity, removedPeers: Set<String>)
    case superseded(currentIdentity: TailscaleIdentity?)
}

internal enum AdmissionFailureInstallOutcome: Sendable {
    case invalidated
    case superseded(currentIdentity: TailscaleIdentity?)
}

internal enum IdentityWaitOutcome: Sendable {
    case completed(Result<TailscaleIdentity, Error>)
    case timedOut
    case cancelled

    var isTimedOut: Bool {
        if case .timedOut = self { return true }
        return false
    }
}

/// Single deadline-owned identity query with removable subscribers and zero per-subscriber
/// forwarding tasks. Completion, timeout, or cancellation is published directly to all currently
/// attached subscriber continuations while cancelling the underlying provider task on timeout,
/// explicit cancellation, or when the last reserved subscriber cancels.
internal final class BoundedIdentityRequest: Sendable {
    private struct State {
        var resolvedOutcome: IdentityWaitOutcome?
        var nextSubscriberID: UInt64 = 1
        var reservedSubscribers: Set<UInt64> = []
        var continuations: [UInt64: CheckedContinuation<IdentityWaitOutcome, Never>] = [:]
        var deadlineTask: Task<Void, Never>?
        var task: Task<Void, Never>?
    }

    let generation: UInt64
    private let clock: any SignalingClock
    private let deadlineMs: UInt64
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(generation: UInt64, clock: any SignalingClock, deadlineMs: UInt64) {
        self.generation = generation
        self.clock = clock
        self.deadlineMs = deadlineMs
    }

    static func start(
        generation: UInt64,
        timeoutMs: UInt64,
        provider: any TailscaleIdentityProvider,
        clock: any SignalingClock = ContinuousSignalingClock()
    ) -> (request: BoundedIdentityRequest, initialSubscriberID: UInt64) {
        let clamped = min(timeoutMs, 86_400_000)
        let (sum, overflow) = clock.nowMs().addingReportingOverflow(clamped)
        let deadlineMs = overflow ? UInt64.max : sum
        let request = BoundedIdentityRequest(generation: generation, clock: clock, deadlineMs: deadlineMs)
        let initialID = request.state.withLock { s -> UInt64 in
            let id = s.nextSubscriberID
            s.nextSubscriberID &+= 1
            s.reservedSubscribers.insert(id)
            return id
        }
        request.beginExecution(provider: provider)
        return (request, initialID)
    }

    var isResolved: Bool {
        state.withLock { $0.resolvedOutcome != nil }
    }

    var activeSubscriberCount: Int {
        state.withLock { $0.continuations.count }
    }

    /// Atomically reserves a subscriber slot iff this request has not yet resolved.
    func tryReserveSubscriber() -> UInt64? {
        state.withLock { s in
            guard s.resolvedOutcome == nil else { return nil }
            let id = s.nextSubscriberID
            s.nextSubscriberID &+= 1
            s.reservedSubscribers.insert(id)
            return id
        }
    }

    private func beginExecution(provider: any TailscaleIdentityProvider) {
        let clockRef = self.clock
        let deadline = self.deadlineMs
        let deadlineTask = Task<Void, Never> { [weak self] in
            do {
                try await clockRef.sleep(untilMs: deadline)
            } catch {
                return
            }
            self?.finish(.timedOut, cancelProvider: true)
        }
        let shouldCancelDeadline = state.withLock { s -> Bool in
            if s.resolvedOutcome != nil { return true }
            s.deadlineTask = deadlineTask
            return false
        }
        if shouldCancelDeadline {
            deadlineTask.cancel()
            return
        }

        let task = Task<Void, Never> { [weak self] in
            let result: Result<TailscaleIdentity, Error>
            do {
                result = .success(try await provider.currentIdentity())
            } catch {
                result = .failure(error)
            }
            self?.finish(.completed(result), cancelProvider: false)
        }

        let shouldCancelTask = state.withLock { s -> Bool in
            if s.resolvedOutcome != nil {
                return true
            }
            s.task = task
            return false
        }
        if shouldCancelTask {
            task.cancel()
        }
    }

    /// Cancels the request: stops the deadline task, cancels the underlying provider task, and
    /// publishes `.cancelled` directly to every currently attached subscriber.
    func cancel() {
        finish(.cancelled, cancelProvider: true)
    }

    /// Supersedes an in-flight request with a newer installed result: immediately cancels the stale
    /// provider task and deadline task, and wakes all attached subscribers so they can consult the
    /// newer installed snapshot.
    func supersede(with result: Result<TailscaleIdentity, Error>) {
        finish(.completed(result), cancelProvider: true)
    }

    private struct ExtractedFinish {
        let waiters: [CheckedContinuation<IdentityWaitOutcome, Never>]
        let deadlineTask: Task<Void, Never>?
        let providerTask: Task<Void, Never>?
        let outcome: IdentityWaitOutcome
    }

    private func finishLocked(
        _ s: inout State,
        outcome: IdentityWaitOutcome,
        cancelProvider: Bool
    ) -> ExtractedFinish? {
        guard s.resolvedOutcome == nil else { return nil }
        s.resolvedOutcome = outcome
        let waiters = Array(s.continuations.values)
        s.continuations.removeAll()
        s.reservedSubscribers.removeAll()
        let dt = s.deadlineTask
        s.deadlineTask = nil
        let pt = (cancelProvider || outcome.isTimedOut) ? s.task : nil
        s.task = nil
        return ExtractedFinish(waiters: waiters, deadlineTask: dt, providerTask: pt, outcome: outcome)
    }

    private func finish(_ outcome: IdentityWaitOutcome, cancelProvider: Bool) {
        let effectiveOutcome: IdentityWaitOutcome
        if case .completed = outcome, !cancelProvider, clock.nowMs() >= deadlineMs {
            effectiveOutcome = .timedOut
        } else {
            effectiveOutcome = outcome
        }
        let extracted = state.withLock { s in
            finishLocked(&s, outcome: effectiveOutcome, cancelProvider: cancelProvider)
        }
        guard let extracted else { return }
        extracted.deadlineTask?.cancel()
        extracted.providerTask?.cancel()
        for cont in extracted.waiters {
            cont.resume(returning: extracted.outcome)
        }
    }

    /// Awaits this request's outcome directly (zero forwarding task).
    /// Cancelling the caller's task removes ONLY `subscriberID`; if no reserved subscribers remain,
    /// atomically transitions the request to `.cancelled` under the lock and extracts its timer,
    /// task, and continuations so no racing new subscriber can reserve the dying request.
    func awaitResult(subscriberID: UInt64) async -> IdentityWaitOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let (immediate, extracted): (IdentityWaitOutcome?, ExtractedFinish?) = state.withLock { s in
                    if let outcome = s.resolvedOutcome {
                        s.reservedSubscribers.remove(subscriberID)
                        return (outcome, nil)
                    }
                    if Task.isCancelled || !s.reservedSubscribers.contains(subscriberID) {
                        s.reservedSubscribers.remove(subscriberID)
                        let finished = s.reservedSubscribers.isEmpty
                            ? finishLocked(&s, outcome: .cancelled, cancelProvider: true)
                            : nil
                        return (.cancelled, finished)
                    }
                    s.continuations[subscriberID] = cont
                    return (nil, nil)
                }
                if let extracted {
                    extracted.deadlineTask?.cancel()
                    extracted.providerTask?.cancel()
                    for waiter in extracted.waiters {
                        waiter.resume(returning: extracted.outcome)
                    }
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            let (removedCont, extracted): (CheckedContinuation<IdentityWaitOutcome, Never>?, ExtractedFinish?) = self.state.withLock { s in
                let removed = s.continuations.removeValue(forKey: subscriberID)
                s.reservedSubscribers.remove(subscriberID)
                let finished = (s.reservedSubscribers.isEmpty && s.resolvedOutcome == nil)
                    ? self.finishLocked(&s, outcome: .cancelled, cancelProvider: true)
                    : nil
                return (removed, finished)
            }
            extracted?.deadlineTask?.cancel()
            extracted?.providerTask?.cancel()
            removedCont?.resume(returning: .cancelled)
            if let extracted {
                for waiter in extracted.waiters {
                    waiter.resume(returning: extracted.outcome)
                }
            }
        }
    }
}

internal enum PeerRefreshBeginOutcome: Sendable {
    case alreadyAllowed
    case denied
    case awaitRefresh(generation: UInt64, request: BoundedIdentityRequest, subscriberID: UInt64)
}

internal enum PeerRefreshCompleteOutcome: Sendable {
    case allowed(removedPeers: Set<String>)
    case denied(removedPeers: Set<String>)
    case selfAddressChanged(oldAddress: String, newAddress: String)
    case identityFailed(errorDescription: String)
}

/// Result of the atomic `acceptOffer` transaction on `CoreCredentialExecutor`.
public enum AcceptOfferOutcome: Sendable {
    /// Offer was authenticated, ticket registered, and `onOffer` was already delivered synchronously
    /// inside the admission authority actor before returning.
    case offerDispatched(linkID: UUID, ticket: UUID, offer: VerifiedOffer)
    case sendAndClose(WireFrame)
    case close
}

/// Result of an atomic `commitAnswer` or `reject` transaction on `CoreCredentialExecutor`.
public enum ReplyCommitOutcome: Sendable {
    /// Ticket was not held (already invalidated, cancelled, unknown, or mismatched link/session)
    /// or failed validation before enqueueing any wire frame.
    case rejectedWithoutWrite(
        linkID: UUID?,
        connectionID: UUID?,
        connection: (any SignalingConnection)?,
        failure: SignalFailure,
        notifyReplied: Bool
    )
    /// Validated, Receiver commit ran (for Answer), and outbound frame (if non-nil) was synchronously
    /// enqueued onto `connection` inside the serialized authority step.
    case enqueued(
        linkID: UUID,
        connectionID: UUID,
        connection: any SignalingConnection,
        writeWaiter: EnqueuedWriteWaiter?,
        commitFailure: SignalFailure?
    )
}

internal typealias AuthorityOfferAction = AcceptOfferOutcome
internal typealias AuthorityReplyCommitOutcome = ReplyCommitOutcome

/// Pure-state admission authority core embedded directly inside `CoreCredentialExecutor`
/// (and inside `FallbackAdmissionAuthority` for non-Core test codecs).
/// Owns current tailnet membership (with one shared request generation for every identity query),
/// active listener generation/target, open exchanges with revocable admission tokens,
/// held Offer tickets, and in-flight final reply writes.
struct AdmissionAuthorityCore {
    struct InFlightPeerRefresh {
        let generation: UInt64
        let listenerGeneration: UInt64
        let expectedSelfAddress: String
        let request: BoundedIdentityRequest
    }

    struct OpenExchangeEntry {
        let exchangeID: UUID
        let token: ExchangeAdmissionToken
        let kind: ExchangeKind
        let boundary: LinkBoundary
        /// `nil` only for standalone executor exchanges opened without an attached listener.
        let expectedTarget: SignalingBoundTarget?
        let listenerGeneration: UInt64
        let closeConnection: @Sendable () -> Void
    }

    struct HeldOfferTicket {
        let linkID: UUID
        let ticket: UUID
        let session: UUID
        let revision: UUID
        let exchangeID: UUID
        let token: ExchangeAdmissionToken?
        let boundary: LinkBoundary
        let expectedTarget: SignalingBoundTarget
        let listenerGeneration: UInt64
        let connection: any SignalingConnection
        let watchState: OfferWatchStateBox
        /// Used only by `FallbackAdmissionAuthority` for non-Core test codecs.
        let fallbackExchange: (any ServerSignalingExchange)?
    }

    struct InFlightWriteEntry {
        let connectionID: UUID
        let remoteAddress: String
        let revision: UUID?
        let listenerGeneration: UInt64
        let connection: any SignalingConnection
    }

    struct EvictionBatch {
        let exchanges: [OpenExchangeEntry]
        let tickets: [HeldOfferTicket]
        let writes: [InFlightWriteEntry]

        static let empty = EvictionBatch(exchanges: [], tickets: [], writes: [])
    }

    /// Single monotonic request generation shared by EVERY identity query (reconcile, peer-miss refresh, stop).
    private(set) var nextIdentityQueryGeneration: UInt64 = 0
    /// Highest query generation whose result (snapshot or invalidation) has been installed.
    private(set) var lastInstalledIdentityGeneration: UInt64 = 0
    /// Highest listener reconcile generation observed by the authority.
    private(set) var highestReconcileGeneration: UInt64 = 0

    private(set) var currentIdentity: TailscaleIdentity?
    private(set) var currentBoundTarget: SignalingBoundTarget?
    private(set) var listenerGeneration: UInt64 = 0
    private(set) var isStopped: Bool = true
    private(set) var inFlightPeerRefresh: InFlightPeerRefresh?

    private(set) var openExchanges: [UUID: OpenExchangeEntry] = [:]
    private(set) var offerTickets: [UUID: HeldOfferTicket] = [:]
    private(set) var inFlightWrites: [UUID: InFlightWriteEntry] = [:]

    private var invalidatedTicketOrder: [UUID] = []
    private var invalidatedTicketFailures: [UUID: SignalFailure] = [:]
    private static let maxTrackedInvalidatedTickets = 256

    var listenerHooks: AdmissionAuthorityListenerHooks?

    mutating func beginIdentityQuery(reconcileGeneration: UInt64? = nil) -> UInt64 {
        if let reconcileGeneration, reconcileGeneration > highestReconcileGeneration {
            highestReconcileGeneration = reconcileGeneration
        }
        nextIdentityQueryGeneration &+= 1
        return nextIdentityQueryGeneration
    }

    mutating func installReconcileIdentity(
        generation: UInt64,
        identity: TailscaleIdentity
    ) -> (outcome: AdmissionIdentityInstallOutcome, evicted: EvictionBatch) {
        guard generation > lastInstalledIdentityGeneration else {
            return (.superseded(currentIdentity: currentIdentity), .empty)
        }
        let previousPeers = currentIdentity?.peerAddresses ?? []
        lastInstalledIdentityGeneration = generation
        currentIdentity = identity
        if let inflight = inFlightPeerRefresh, inflight.generation <= generation {
            inflight.request.supersede(with: .success(identity))
            inFlightPeerRefresh = nil
        }
        let removed = previousPeers.subtracting(identity.peerAddresses)
        let evicted = evictNotIn(validPeers: identity.peerAddresses, expectedSelfAddress: identity.selfAddress)
        return (.installed(identity: identity, removedPeers: removed), evicted)
    }

    mutating func installIdentityFailure(
        generation: UInt64
    ) -> (outcome: AdmissionFailureInstallOutcome, evicted: EvictionBatch) {
        guard generation > lastInstalledIdentityGeneration else {
            return (.superseded(currentIdentity: currentIdentity), .empty)
        }
        lastInstalledIdentityGeneration = generation
        currentIdentity = nil
        if let inflight = inFlightPeerRefresh, inflight.generation <= generation {
            inflight.request.cancel()
            inFlightPeerRefresh = nil
        }
        let evicted = drainAll(ticketFailure: .cancelled)
        return (.invalidated, evicted)
    }

    mutating func invalidateIdentityUnconditionally(reconcileGeneration: UInt64? = nil) -> (applied: Bool, evicted: EvictionBatch) {
        if let reconcileGeneration {
            guard reconcileGeneration >= highestReconcileGeneration else {
                return (false, .empty)
            }
            highestReconcileGeneration = reconcileGeneration
        }
        nextIdentityQueryGeneration &+= 1
        lastInstalledIdentityGeneration = nextIdentityQueryGeneration
        currentIdentity = nil
        inFlightPeerRefresh?.request.cancel()
        inFlightPeerRefresh = nil
        return (true, drainAll(ticketFailure: .cancelled))
    }

    mutating func activateListener(
        generation: UInt64,
        reconcileGeneration: UInt64? = nil,
        target: SignalingBoundTarget
    ) -> (activated: Bool, evicted: EvictionBatch) {
        // Strictly monotonic generation check: an older startup or superseded reconcile can NEVER
        // overwrite a newer generation.
        if let reconcileGeneration {
            guard reconcileGeneration >= highestReconcileGeneration else {
                return (false, .empty)
            }
        }
        guard generation > listenerGeneration else {
            return (false, .empty)
        }
        if let reconcileGeneration {
            highestReconcileGeneration = reconcileGeneration
        }
        let evicted = drainAll(ticketFailure: .cancelled)
        listenerGeneration = generation
        currentBoundTarget = target
        isStopped = false
        return (true, evicted)
    }

    mutating func markListenerStopped(
        newListenerGeneration: UInt64,
        reconcileGeneration: UInt64? = nil,
        invalidateIdentity: Bool
    ) -> (applied: Bool, evicted: EvictionBatch) {
        // Generation-conditional stop: an older teardown, failed startup, or superseded reconcile
        // CANNOT disable or drain a newer listener generation or wipe out its identity.
        if let reconcileGeneration {
            guard reconcileGeneration >= highestReconcileGeneration else {
                return (false, .empty)
            }
        }
        guard newListenerGeneration >= listenerGeneration else {
            return (false, .empty)
        }
        if let reconcileGeneration {
            highestReconcileGeneration = reconcileGeneration
        }
        listenerGeneration = newListenerGeneration
        currentBoundTarget = nil
        isStopped = true
        inFlightPeerRefresh?.request.cancel()
        inFlightPeerRefresh = nil
        let evicted = drainAll(ticketFailure: .cancelled)
        if invalidateIdentity {
            nextIdentityQueryGeneration &+= 1
            lastInstalledIdentityGeneration = nextIdentityQueryGeneration
            currentIdentity = nil
        }
        return (true, evicted)
    }

    func isListenerActive(generation: UInt64, target: SignalingBoundTarget) -> Bool {
        !isStopped
            && listenerGeneration == generation
            && currentBoundTarget == target
    }

    func isBoundaryValid(_ boundary: LinkBoundary) -> Bool {
        guard !isStopped,
              let target = currentBoundTarget,
              let identity = currentIdentity
        else {
            return false
        }
        return boundary.localAddress == target.address
            && boundary.localInterfaceIndex == target.interfaceIndex
            && identity.selfAddress == target.address
            && identity.peerAddresses.contains(boundary.remoteAddress)
    }

    func isPeerCurrentlyAllowed(
        remoteIP: String,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64
    ) -> Bool {
        guard !isStopped,
              self.listenerGeneration == listenerGeneration,
              currentBoundTarget == expectedTarget,
              let identity = currentIdentity,
              identity.selfAddress == expectedTarget.address,
              identity.peerAddresses.contains(remoteIP)
        else {
            return false
        }
        return true
    }

    mutating func registerOpenExchange(
        exchangeID: UUID,
        kind: ExchangeKind,
        boundary: LinkBoundary,
        closeConnection: @escaping @Sendable () -> Void
    ) -> ExchangeAdmissionToken? {
        guard !isStopped,
              let target = currentBoundTarget,
              boundary.localAddress == target.address,
              boundary.localInterfaceIndex == target.interfaceIndex,
              let identity = currentIdentity,
              identity.selfAddress == target.address,
              identity.peerAddresses.contains(boundary.remoteAddress)
        else {
            return nil
        }
        let token = ExchangeAdmissionToken(
            exchangeID: exchangeID,
            tokenID: UUID(),
            listenerGeneration: listenerGeneration
        )
        openExchanges[exchangeID] = OpenExchangeEntry(
            exchangeID: exchangeID,
            token: token,
            kind: kind,
            boundary: boundary,
            expectedTarget: target,
            listenerGeneration: listenerGeneration,
            closeConnection: closeConnection
        )
        return token
    }

    mutating func registerStandaloneOpenExchange(
        exchangeID: UUID,
        kind: ExchangeKind,
        boundary: LinkBoundary,
        closeConnection: @escaping @Sendable () -> Void
    ) -> ExchangeAdmissionToken {
        let token = ExchangeAdmissionToken(
            exchangeID: exchangeID,
            tokenID: UUID(),
            listenerGeneration: listenerGeneration
        )
        openExchanges[exchangeID] = OpenExchangeEntry(
            exchangeID: exchangeID,
            token: token,
            kind: kind,
            boundary: boundary,
            expectedTarget: nil,
            listenerGeneration: listenerGeneration,
            closeConnection: closeConnection
        )
        return token
    }

    func authorizeExchange(exchangeID: UUID, token: ExchangeAdmissionToken) -> OpenExchangeEntry? {
        guard let entry = openExchanges[exchangeID],
              entry.token == token
        else {
            return nil
        }
        if let expectedTarget = entry.expectedTarget {
            guard isPeerCurrentlyAllowed(
                remoteIP: entry.boundary.remoteAddress,
                expectedTarget: expectedTarget,
                listenerGeneration: entry.listenerGeneration
            ) else {
                return nil
            }
        }
        return entry
    }

    @discardableResult
    mutating func removeOpenExchange(exchangeID: UUID, token: ExchangeAdmissionToken? = nil) -> OpenExchangeEntry? {
        guard let existing = openExchanges[exchangeID] else { return nil }
        if let token, existing.token != token {
            return nil
        }
        return openExchanges.removeValue(forKey: exchangeID)
    }

    // MARK: - Offer Tickets & In-Flight Writes

    mutating func registerOfferTicket(_ held: HeldOfferTicket) {
        offerTickets[held.ticket] = held
    }

    func peekOfferTicket(_ ticket: UUID) -> HeldOfferTicket? {
        offerTickets[ticket]
    }

    @discardableResult
    mutating func removeOfferTicket(_ ticket: UUID, recordFailure: SignalFailure? = nil) -> HeldOfferTicket? {
        guard let removed = offerTickets.removeValue(forKey: ticket) else { return nil }
        if let recordFailure {
            recordInvalidatedTicket(ticket, failure: recordFailure)
        }
        return removed
    }

    @discardableResult
    mutating func removeOfferTicket(forConnectionID connectionID: UUID, recordFailure: SignalFailure? = nil) -> HeldOfferTicket? {
        guard let found = offerTickets.values.first(where: { $0.exchangeID == connectionID }) else {
            return nil
        }
        return removeOfferTicket(found.ticket, recordFailure: recordFailure)
    }

    func invalidatedFailure(for ticket: UUID) -> SignalFailure? {
        invalidatedTicketFailures[ticket]
    }

    mutating func recordInvalidatedTicket(_ ticket: UUID, failure: SignalFailure) {
        if invalidatedTicketFailures[ticket] == nil {
            invalidatedTicketOrder.append(ticket)
            if invalidatedTicketOrder.count > Self.maxTrackedInvalidatedTickets {
                let oldest = invalidatedTicketOrder.removeFirst()
                invalidatedTicketFailures.removeValue(forKey: oldest)
            }
        }
        invalidatedTicketFailures[ticket] = failure
    }

    mutating func registerInFlightWrite(_ entry: InFlightWriteEntry) {
        inFlightWrites[entry.connectionID] = entry
    }

    @discardableResult
    mutating func finishInFlightWrite(connectionID: UUID) -> InFlightWriteEntry? {
        inFlightWrites.removeValue(forKey: connectionID)
    }

    /// Immediately invalidates every held Offer ticket and in-flight reply write matching any revision in `revisions`.
    mutating func invalidateRevisions(_ revisions: Set<UUID>) -> (tickets: [HeldOfferTicket], writes: [InFlightWriteEntry]) {
        guard !revisions.isEmpty else { return ([], []) }

        let doomedTicketIDs = offerTickets.compactMap { id, held -> UUID? in
            revisions.contains(held.revision) ? id : nil
        }
        var evictedTickets: [HeldOfferTicket] = []
        evictedTickets.reserveCapacity(doomedTicketIDs.count)
        for tid in doomedTicketIDs {
            if let removed = offerTickets.removeValue(forKey: tid) {
                recordInvalidatedTicket(tid, failure: .notRecognised)
                _ = openExchanges.removeValue(forKey: removed.exchangeID)
                evictedTickets.append(removed)
            }
        }

        let doomedWriteIDs = inFlightWrites.compactMap { connID, write -> UUID? in
            if let rev = write.revision, revisions.contains(rev) { return connID }
            return nil
        }
        var evictedWrites: [InFlightWriteEntry] = []
        evictedWrites.reserveCapacity(doomedWriteIDs.count)
        for cid in doomedWriteIDs {
            if let removed = inFlightWrites.removeValue(forKey: cid) {
                evictedWrites.append(removed)
            }
        }

        return (evictedTickets, evictedWrites)
    }

    // MARK: - Peer-Miss Refresh Coalescing

    mutating func beginOrJoinPeerRefresh(
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64,
        timeoutMs: UInt64,
        provider: any TailscaleIdentityProvider
    ) -> PeerRefreshBeginOutcome {
        guard !isStopped, self.listenerGeneration == listenerGeneration else {
            return .denied
        }

        if let identity = currentIdentity,
           identity.selfAddress == expectedSelfAddress,
           identity.peerAddresses.contains(remoteIP)
        {
            return .alreadyAllowed
        }

        if let existing = inFlightPeerRefresh,
           existing.listenerGeneration == listenerGeneration,
           existing.expectedSelfAddress == expectedSelfAddress,
           let subscriberID = existing.request.tryReserveSubscriber()
        {
            return .awaitRefresh(
                generation: existing.generation,
                request: existing.request,
                subscriberID: subscriberID
            )
        }

        let gen = beginIdentityQuery()
        let (request, subscriberID) = BoundedIdentityRequest.start(
            generation: gen,
            timeoutMs: timeoutMs,
            provider: provider
        )
        inFlightPeerRefresh = InFlightPeerRefresh(
            generation: gen,
            listenerGeneration: listenerGeneration,
            expectedSelfAddress: expectedSelfAddress,
            request: request
        )
        return .awaitRefresh(generation: gen, request: request, subscriberID: subscriberID)
    }

    mutating func completePeerRefresh(
        generation: UInt64,
        result: Result<TailscaleIdentity, Error>,
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64
    ) -> (outcome: PeerRefreshCompleteOutcome, evicted: EvictionBatch) {
        if inFlightPeerRefresh?.generation == generation {
            inFlightPeerRefresh = nil
        }

        guard !isStopped, self.listenerGeneration == listenerGeneration else {
            return (.denied(removedPeers: []), .empty)
        }

        // If this refresh was already installed by a coalesced peer or superseded by a newer query
        // (either reconcile or another refresh), NEVER overwrite the newer snapshot — consult the
        // currently installed snapshot directly to decide admission for this caller.
        if generation <= lastInstalledIdentityGeneration {
            if let identity = currentIdentity,
               identity.selfAddress == expectedSelfAddress,
               identity.peerAddresses.contains(remoteIP)
            {
                return (.allowed(removedPeers: []), .empty)
            }
            return (.denied(removedPeers: []), .empty)
        }

        switch result {
        case .success(let fresh):
            guard fresh.selfAddress == expectedSelfAddress else {
                lastInstalledIdentityGeneration = generation
                currentIdentity = nil
                let evicted = drainAll(ticketFailure: .boundaryViolation)
                return (.selfAddressChanged(oldAddress: expectedSelfAddress, newAddress: fresh.selfAddress), evicted)
            }

            let previousPeers = currentIdentity?.peerAddresses ?? []
            lastInstalledIdentityGeneration = generation
            currentIdentity = fresh
            let removed = previousPeers.subtracting(fresh.peerAddresses)
            let evicted = evictNotIn(validPeers: fresh.peerAddresses, expectedSelfAddress: fresh.selfAddress)
            if fresh.peerAddresses.contains(remoteIP) {
                return (.allowed(removedPeers: removed), evicted)
            }
            return (.denied(removedPeers: removed), evicted)

        case .failure(let error):
            lastInstalledIdentityGeneration = generation
            currentIdentity = nil
            let evicted = drainAll(ticketFailure: .cancelled)
            return (.identityFailed(errorDescription: "\(error)"), evicted)
        }
    }

    // MARK: - Peer Eviction & Private Eviction Helpers

    /// Immediately evicts `remoteAddress` from the current installed tailnet identity (if present)
    /// and removes every open exchange, held Offer ticket, and in-flight write for `remoteAddress`.
    mutating func evictPeer(_ remoteAddress: String) -> EvictionBatch {
        if let identity = currentIdentity, identity.peerAddresses.contains(remoteAddress) {
            var remainingPeers = identity.peerAddresses
            remainingPeers.remove(remoteAddress)
            if let updated = TailscaleIdentity(selfAddress: identity.selfAddress, peerAddresses: remainingPeers) {
                currentIdentity = updated
            }
        }

        let doomedTicketIDs = offerTickets.compactMap { id, held -> UUID? in
            held.boundary.remoteAddress == remoteAddress ? id : nil
        }
        var evictedTickets: [HeldOfferTicket] = []
        evictedTickets.reserveCapacity(doomedTicketIDs.count)
        for tid in doomedTicketIDs {
            if let removed = offerTickets.removeValue(forKey: tid) {
                recordInvalidatedTicket(tid, failure: .boundaryViolation)
                _ = openExchanges.removeValue(forKey: removed.exchangeID)
                evictedTickets.append(removed)
            }
        }

        let doomedExIDs = openExchanges.compactMap { id, entry -> UUID? in
            entry.boundary.remoteAddress == remoteAddress ? id : nil
        }
        var evictedExchanges: [OpenExchangeEntry] = []
        evictedExchanges.reserveCapacity(doomedExIDs.count)
        for id in doomedExIDs {
            if let removed = openExchanges.removeValue(forKey: id) {
                evictedExchanges.append(removed)
            }
        }

        let doomedWriteIDs = inFlightWrites.compactMap { cid, write -> UUID? in
            write.remoteAddress == remoteAddress ? cid : nil
        }
        var evictedWrites: [InFlightWriteEntry] = []
        evictedWrites.reserveCapacity(doomedWriteIDs.count)
        for cid in doomedWriteIDs {
            if let removed = inFlightWrites.removeValue(forKey: cid) {
                evictedWrites.append(removed)
            }
        }

        return EvictionBatch(exchanges: evictedExchanges, tickets: evictedTickets, writes: evictedWrites)
    }

    private mutating func evictNotIn(
        validPeers: Set<String>,
        expectedSelfAddress: String
    ) -> EvictionBatch {
        let doomedTicketIDs = offerTickets.compactMap { id, held -> UUID? in
            if held.boundary.localAddress != expectedSelfAddress || !validPeers.contains(held.boundary.remoteAddress) {
                return id
            }
            return nil
        }
        var evictedTickets: [HeldOfferTicket] = []
        evictedTickets.reserveCapacity(doomedTicketIDs.count)
        for tid in doomedTicketIDs {
            if let removed = offerTickets.removeValue(forKey: tid) {
                recordInvalidatedTicket(tid, failure: .boundaryViolation)
                _ = openExchanges.removeValue(forKey: removed.exchangeID)
                evictedTickets.append(removed)
            }
        }

        let doomedExIDs = openExchanges.compactMap { id, entry -> UUID? in
            if entry.boundary.localAddress != expectedSelfAddress || !validPeers.contains(entry.boundary.remoteAddress) {
                return id
            }
            return nil
        }
        var evictedExchanges: [OpenExchangeEntry] = []
        evictedExchanges.reserveCapacity(doomedExIDs.count)
        for id in doomedExIDs {
            if let removed = openExchanges.removeValue(forKey: id) {
                evictedExchanges.append(removed)
            }
        }

        let doomedWriteIDs = inFlightWrites.compactMap { cid, write -> UUID? in
            validPeers.contains(write.remoteAddress) ? nil : cid
        }
        var evictedWrites: [InFlightWriteEntry] = []
        evictedWrites.reserveCapacity(doomedWriteIDs.count)
        for cid in doomedWriteIDs {
            if let removed = inFlightWrites.removeValue(forKey: cid) {
                evictedWrites.append(removed)
            }
        }

        return EvictionBatch(exchanges: evictedExchanges, tickets: evictedTickets, writes: evictedWrites)
    }

    private mutating func drainAll(ticketFailure: SignalFailure) -> EvictionBatch {
        let drainedTickets = Array(offerTickets.values)
        for held in drainedTickets {
            recordInvalidatedTicket(held.ticket, failure: ticketFailure)
            _ = openExchanges.removeValue(forKey: held.exchangeID)
        }
        offerTickets.removeAll()

        let drainedExchanges = Array(openExchanges.values)
        openExchanges.removeAll()

        let drainedWrites = Array(inFlightWrites.values)
        inFlightWrites.removeAll()

        return EvictionBatch(exchanges: drainedExchanges, tickets: drainedTickets, writes: drainedWrites)
    }
}

/// Serialized admission authority protocol implemented directly by `CoreCredentialExecutor`
/// (and by `FallbackAdmissionAuthority` for non-Core test codecs).
internal protocol SignalingAdmissionAuthority: Actor {
    var pendingTicketCount: Int { get async }
    var inFlightPeerRefreshSubscriberCount: Int { get async }

    func attachListenerHooks(_ hooks: AdmissionAuthorityListenerHooks?) async
    func beginIdentityQuery(reconcileGeneration: UInt64?) async -> UInt64
    func installReconcileIdentity(generation: UInt64, identity: TailscaleIdentity) async -> AdmissionIdentityInstallOutcome
    func installIdentityFailure(generation: UInt64) async -> AdmissionFailureInstallOutcome
    func invalidateIdentityUnconditionally(reconcileGeneration: UInt64?) async
    func activateListener(generation: UInt64, reconcileGeneration: UInt64?, target: SignalingBoundTarget) async -> Bool
    func markListenerStopped(
        newListenerGeneration: UInt64,
        reconcileGeneration: UInt64?,
        invalidateIdentity: Bool,
        notifyTicketCancellation: Bool
    ) async
    func isListenerActive(generation: UInt64, target: SignalingBoundTarget) async -> Bool
    func currentInstalledIdentity() async -> TailscaleIdentity?
    func isBoundaryValid(_ boundary: LinkBoundary) async -> Bool
    func isPeerCurrentlyAllowed(
        remoteIP: String,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64
    ) async -> Bool
    func beginOrJoinPeerRefresh(
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64,
        timeoutMs: UInt64,
        provider: any TailscaleIdentityProvider
    ) async -> PeerRefreshBeginOutcome
    func completePeerRefresh(
        generation: UInt64,
        result: Result<TailscaleIdentity, Error>,
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64
    ) async -> PeerRefreshCompleteOutcome

    func registerFallbackOfferTicket(
        linkID: UUID,
        ticket: UUID,
        offer: VerifiedOffer,
        exchangeID: UUID,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        connection: any SignalingConnection,
        watchState: OfferWatchStateBox,
        exchange: any ServerSignalingExchange
    ) async -> Bool

    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        frameWaitTimeoutMs: UInt64,
        commit: @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> AuthorityReplyCommitOutcome

    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply,
        frameWaitTimeoutMs: UInt64
    ) async -> AuthorityReplyCommitOutcome

    func cancelTicket(_ ticket: UUID) async -> (connectionID: UUID, connection: any SignalingConnection)?
    func handleTicketDisconnect(ticket: UUID, reason: SignalFailure) async
    func closeConnection(_ connectionID: UUID) async
}

/// Internal protocol allowing `SignalingListener` to bind directly to a `CoreCredentialExecutor`
/// when initialized with `CoreServerSignalingCodec` (or a test wrapper around it).
internal protocol AdmissionAuthorityBackedCodec: SignalingServerCodec {
    var admissionAuthority: any SignalingAdmissionAuthority { get }
}

/// Internal protocol allowing `CoreSessionServerExchange` (and test wrappers around it) to accept an Offer
/// and register its held Offer ticket atomically inside `CoreCredentialExecutor` in one serialized step.
internal protocol AuthorityOfferAcceptingExchange: ServerSignalingExchange {
    func acceptOfferOnAuthority(
        frame: WireFrame,
        waitToken: UInt64?,
        connection: any SignalingConnection,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        watchState: OfferWatchStateBox,
        newID: @escaping @Sendable () -> UUID
    ) async -> AuthorityOfferAction
}

/// Lightweight fallback admission authority used only when `SignalingListener` is initialized
/// with a non-Core test codec (e.g. `FakeServerCodec`), sharing the exact same `AdmissionAuthorityCore`.
internal actor FallbackAdmissionAuthority: SignalingAdmissionAuthority {
    private var core = AdmissionAuthorityCore()

    var pendingTicketCount: Int { core.offerTickets.count }
    var inFlightPeerRefreshSubscriberCount: Int { core.inFlightPeerRefresh?.request.activeSubscriberCount ?? 0 }

    func attachListenerHooks(_ hooks: AdmissionAuthorityListenerHooks?) {
        core.listenerHooks = hooks
    }

    func beginIdentityQuery(reconcileGeneration: UInt64?) -> UInt64 {
        core.beginIdentityQuery(reconcileGeneration: reconcileGeneration)
    }

    func installReconcileIdentity(generation: UInt64, identity: TailscaleIdentity) -> AdmissionIdentityInstallOutcome {
        let (outcome, evicted) = core.installReconcileIdentity(generation: generation, identity: identity)
        applyEvictions(evicted, notifyTicketCancellation: true, reason: .boundaryViolation)
        return outcome
    }

    func installIdentityFailure(generation: UInt64) -> AdmissionFailureInstallOutcome {
        let (outcome, evicted) = core.installIdentityFailure(generation: generation)
        applyEvictions(evicted, notifyTicketCancellation: true, reason: .cancelled)
        return outcome
    }

    func invalidateIdentityUnconditionally(reconcileGeneration: UInt64?) {
        let (applied, evicted) = core.invalidateIdentityUnconditionally(reconcileGeneration: reconcileGeneration)
        if applied {
            applyEvictions(evicted, notifyTicketCancellation: true, reason: .cancelled)
        }
    }

    func activateListener(generation: UInt64, reconcileGeneration: UInt64?, target: SignalingBoundTarget) -> Bool {
        let (activated, evicted) = core.activateListener(
            generation: generation,
            reconcileGeneration: reconcileGeneration,
            target: target
        )
        if activated {
            applyEvictions(evicted, notifyTicketCancellation: true, reason: .cancelled)
        }
        return activated
    }

    func markListenerStopped(
        newListenerGeneration: UInt64,
        reconcileGeneration: UInt64?,
        invalidateIdentity: Bool,
        notifyTicketCancellation: Bool
    ) async {
        let (applied, evicted) = core.markListenerStopped(
            newListenerGeneration: newListenerGeneration,
            reconcileGeneration: reconcileGeneration,
            invalidateIdentity: invalidateIdentity
        )
        if applied {
            await applyEvictionsAwaitingAbort(
                evicted,
                notifyTicketCancellation: notifyTicketCancellation,
                reason: .cancelled
            )
        }
    }

    func isListenerActive(generation: UInt64, target: SignalingBoundTarget) -> Bool {
        core.isListenerActive(generation: generation, target: target)
    }

    func currentInstalledIdentity() -> TailscaleIdentity? {
        core.currentIdentity
    }

    func isBoundaryValid(_ boundary: LinkBoundary) -> Bool {
        core.isBoundaryValid(boundary)
    }

    func isPeerCurrentlyAllowed(
        remoteIP: String,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64
    ) -> Bool {
        core.isPeerCurrentlyAllowed(
            remoteIP: remoteIP,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration
        )
    }

    func beginOrJoinPeerRefresh(
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64,
        timeoutMs: UInt64,
        provider: any TailscaleIdentityProvider
    ) -> PeerRefreshBeginOutcome {
        core.beginOrJoinPeerRefresh(
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration,
            timeoutMs: timeoutMs,
            provider: provider
        )
    }

    func completePeerRefresh(
        generation: UInt64,
        result: Result<TailscaleIdentity, Error>,
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64
    ) -> PeerRefreshCompleteOutcome {
        let (outcome, evicted) = core.completePeerRefresh(
            generation: generation,
            result: result,
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration
        )
        applyEvictions(evicted, notifyTicketCancellation: true, reason: .boundaryViolation)
        return outcome
    }

    func registerFallbackOfferTicket(
        linkID: UUID,
        ticket: UUID,
        offer: VerifiedOffer,
        exchangeID: UUID,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        connection: any SignalingConnection,
        watchState: OfferWatchStateBox,
        exchange: any ServerSignalingExchange
    ) async -> Bool {
        guard core.isPeerCurrentlyAllowed(
            remoteIP: boundary.remoteAddress,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration
        ),
            !connection.isClosedSnapshot
        else {
            connection.stopDisconnectWatch()
            await exchange.abort(waitToken: nil, reason: watchState.disconnectReason ?? .cancelled)
            return false
        }
        if let socketFailure = connection.checkLiveBeforeTicketTransfer() {
            connection.stopDisconnectWatch()
            await exchange.abort(waitToken: nil, reason: socketFailure)
            return false
        }
        if let priorDisconnect = watchState.bindTicketIfLive(ticket) {
            connection.stopDisconnectWatch()
            await exchange.abort(waitToken: nil, reason: priorDisconnect)
            return false
        }
        core.registerOfferTicket(
            AdmissionAuthorityCore.HeldOfferTicket(
                linkID: linkID,
                ticket: ticket,
                session: offer.session,
                revision: offer.revision,
                exchangeID: exchangeID,
                token: nil,
                boundary: boundary,
                expectedTarget: expectedTarget,
                listenerGeneration: listenerGeneration,
                connection: connection,
                watchState: watchState,
                fallbackExchange: exchange
            )
        )
        // Deliver Offer synchronously inside the same serialized authority step that registered the ticket.
        core.listenerHooks?.onOffer?(
            linkID,
            ticket,
            offer.peer,
            offer.revision,
            offer.session,
            boundary,
            offer.sdp
        )
        return true
    }

    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        frameWaitTimeoutMs: UInt64,
        commit: @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> AuthorityReplyCommitOutcome {
        await withoutActuallyEscaping(commit) { escapingCommit in
            await performFallbackReply(
                linkID: linkID,
                ticket: ticket,
                session: session,
                reply: .answer(sdp),
                frameWaitTimeoutMs: frameWaitTimeoutMs,
                commit: escapingCommit
            )
        }
    }

    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply,
        frameWaitTimeoutMs: UInt64
    ) async -> AuthorityReplyCommitOutcome {
        await performFallbackReply(
            linkID: linkID,
            ticket: ticket,
            session: session,
            reply: reply.asReply,
            frameWaitTimeoutMs: frameWaitTimeoutMs,
            commit: nil
        )
    }

    private func performFallbackReply(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: Reply,
        frameWaitTimeoutMs: UInt64,
        commit: (@Sendable (AnswerCommitContext) -> AnswerCommitDecision)?
    ) async -> AuthorityReplyCommitOutcome {
        guard let peeked = core.peekOfferTicket(ticket) else {
            let failure = core.invalidatedFailure(for: ticket) ?? .cancelled
            return .rejectedWithoutWrite(linkID: nil, connectionID: nil, connection: nil, failure: failure, notifyReplied: false)
        }
        guard peeked.linkID == linkID, peeked.session == session else {
            return .rejectedWithoutWrite(linkID: nil, connectionID: nil, connection: nil, failure: .malformed, notifyReplied: false)
        }
        guard let held = core.removeOfferTicket(ticket), let exchange = held.fallbackExchange else {
            return .rejectedWithoutWrite(linkID: nil, connectionID: nil, connection: nil, failure: .cancelled, notifyReplied: false)
        }

        held.connection.stopDisconnectWatch()

        guard core.isPeerCurrentlyAllowed(
            remoteIP: held.boundary.remoteAddress,
            expectedTarget: held.expectedTarget,
            listenerGeneration: held.listenerGeneration
        ) else {
            await exchange.abort(waitToken: nil, reason: .boundaryViolation)
            return .rejectedWithoutWrite(
                linkID: held.linkID,
                connectionID: held.exchangeID,
                connection: held.connection,
                failure: .boundaryViolation,
                notifyReplied: true
            )
        }

        let encoded = await exchange.encodeReply(reply)

        // Recheck membership after mock async codec await before committing or enqueueing.
        guard core.isPeerCurrentlyAllowed(
            remoteIP: held.boundary.remoteAddress,
            expectedTarget: held.expectedTarget,
            listenerGeneration: held.listenerGeneration
        ) else {
            await exchange.abort(waitToken: nil, reason: .boundaryViolation)
            return .rejectedWithoutWrite(
                linkID: held.linkID,
                connectionID: held.exchangeID,
                connection: held.connection,
                failure: .boundaryViolation,
                notifyReplied: true
            )
        }

        var finalFrame = encoded.frame
        var finalCommitFailure = encoded.commitFailure

        if case .answer = reply, encoded.commitFailure == nil, encoded.frame != nil {
            guard let commit else {
                await exchange.abort(waitToken: nil, reason: .malformed)
                return .rejectedWithoutWrite(
                    linkID: held.linkID,
                    connectionID: held.exchangeID,
                    connection: held.connection,
                    failure: .malformed,
                    notifyReplied: true
                )
            }
            let context = AnswerCommitContext(
                exchangeID: held.exchangeID,
                linkID: held.linkID,
                ticket: held.ticket,
                session: held.session,
                revision: held.revision,
                boundary: held.boundary
            )
            switch commit(context) {
            case .commit:
                break
            case .refuse(let refusalReply, let failure):
                let refusalEncoded = await exchange.encodeReply(refusalReply.asReply)
                finalFrame = refusalEncoded.frame
                finalCommitFailure = failure
            }
        }

        let releaseHook = core.listenerHooks?.onConnectionReleased
        let repliedHook = core.listenerHooks?.onReplied
        let conn = held.connection
        let connID = held.exchangeID
        let linkID = held.linkID
        let ticket = held.ticket
        let capturedCommitFailure = finalCommitFailure

        if let frame = finalFrame {
            let waiter = EnqueuedWriteWaiter()
            let completionState = OSAllocatedUnfairLock(initialState: (done: false, returnedFromEnqueue: false))
            core.registerInFlightWrite(
                AdmissionAuthorityCore.InFlightWriteEntry(
                    connectionID: connID,
                    remoteAddress: held.boundary.remoteAddress,
                    revision: held.revision,
                    listenerGeneration: held.listenerGeneration,
                    connection: conn
                )
            )
            conn.enqueueWriteFrame(frame, isFinal: true, timeoutMs: frameWaitTimeoutMs) { [weak self] writeResult in
                let (shouldComplete, isAsync): (Bool, Bool) = completionState.withLock { s in
                    guard !s.done else { return (false, false) }
                    s.done = true
                    return (true, s.returnedFromEnqueue)
                }
                guard shouldComplete else { return }
                conn.close()
                releaseHook?(connID)
                let finalResult: Result<Void, SignalFailure> = capturedCommitFailure.map { .failure($0) } ?? writeResult
                repliedHook?(linkID, ticket, finalResult)
                waiter.resolve(finalResult)
                if isAsync, let self {
                    Task { await self.finishInFlightWrite(connectionID: connID) }
                }
            }
            let completedSynchronously = completionState.withLock { s -> Bool in
                s.returnedFromEnqueue = true
                return s.done
            }
            if completedSynchronously {
                _ = core.finishInFlightWrite(connectionID: connID)
            }
            return .enqueued(
                linkID: linkID,
                connectionID: connID,
                connection: conn,
                writeWaiter: waiter,
                commitFailure: finalCommitFailure
            )
        }

        conn.close()
        releaseHook?(connID)
        let finalResult: Result<Void, SignalFailure> = finalCommitFailure.map { .failure($0) } ?? .success(())
        repliedHook?(linkID, ticket, finalResult)
        return .enqueued(
            linkID: linkID,
            connectionID: connID,
            connection: conn,
            writeWaiter: nil,
            commitFailure: finalCommitFailure
        )
    }

    private func finishInFlightWrite(connectionID: UUID) {
        _ = core.finishInFlightWrite(connectionID: connectionID)
    }

    func cancelTicket(_ ticket: UUID) async -> (connectionID: UUID, connection: any SignalingConnection)? {
        guard let held = core.removeOfferTicket(ticket, recordFailure: .cancelled) else {
            return nil
        }
        held.connection.stopDisconnectWatch()
        await held.fallbackExchange?.abort(waitToken: nil, reason: .cancelled)
        return (held.exchangeID, held.connection)
    }

    func handleTicketDisconnect(
        ticket: UUID,
        reason: SignalFailure
    ) async {
        guard let held = core.removeOfferTicket(ticket, recordFailure: reason) else {
            return
        }
        held.connection.stopDisconnectWatch()
        held.connection.close()
        core.listenerHooks?.onConnectionReleased(held.exchangeID)
        core.listenerHooks?.onTicketCancelled?(held.linkID, held.ticket)
        await held.fallbackExchange?.abort(waitToken: nil, reason: reason)
    }

    func closeConnection(_ connectionID: UUID) async {
        let removedExchange = core.removeOpenExchange(exchangeID: connectionID)
        if let write = core.finishInFlightWrite(connectionID: connectionID) {
            write.connection.close()
            core.listenerHooks?.onConnectionReleased(write.connectionID)
        }
        if let held = core.removeOfferTicket(forConnectionID: connectionID, recordFailure: .cancelled) {
            held.connection.stopDisconnectWatch()
            held.connection.close()
            core.listenerHooks?.onConnectionReleased(held.exchangeID)
            core.listenerHooks?.onTicketCancelled?(held.linkID, held.ticket)
            await held.fallbackExchange?.abort(waitToken: nil, reason: .cancelled)
        }
        removedExchange?.closeConnection()
        core.listenerHooks?.onEvictConnection(connectionID)
    }

    private func applyEvictions(
        _ batch: AdmissionAuthorityCore.EvictionBatch,
        notifyTicketCancellation: Bool,
        reason: SignalFailure
    ) {
        for write in batch.writes {
            write.connection.close()
            core.listenerHooks?.onConnectionReleased(write.connectionID)
        }
        for entry in batch.exchanges {
            entry.closeConnection()
            core.listenerHooks?.onEvictConnection(entry.exchangeID)
        }
        for held in batch.tickets {
            held.connection.stopDisconnectWatch()
            held.connection.close()
            core.listenerHooks?.onConnectionReleased(held.exchangeID)
            let ex = held.fallbackExchange
            Task {
                await ex?.abort(waitToken: nil, reason: reason)
            }
            if notifyTicketCancellation {
                core.listenerHooks?.onTicketCancelled?(held.linkID, held.ticket)
            }
        }
    }

    private func applyEvictionsAwaitingAbort(
        _ batch: AdmissionAuthorityCore.EvictionBatch,
        notifyTicketCancellation: Bool,
        reason: SignalFailure
    ) async {
        for write in batch.writes {
            write.connection.close()
            core.listenerHooks?.onConnectionReleased(write.connectionID)
        }
        for entry in batch.exchanges {
            entry.closeConnection()
            core.listenerHooks?.onEvictConnection(entry.exchangeID)
        }
        for held in batch.tickets {
            held.connection.stopDisconnectWatch()
            held.connection.close()
            core.listenerHooks?.onConnectionReleased(held.exchangeID)
            if notifyTicketCancellation {
                core.listenerHooks?.onTicketCancelled?(held.linkID, held.ticket)
            }
        }
        for held in batch.tickets {
            await held.fallbackExchange?.abort(waitToken: nil, reason: reason)
        }
    }
}
