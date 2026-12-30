// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import os

// MARK: - Shared Core Frame Conversion Helpers

enum CoreAdapterHelpers {
    /// Decodes a complete length-prefixed wire frame emitted by MicLinkCore (`u32(len) | type | body`)
    /// back into a `WireFrame` so `SignalingConnection.writeFrame` encodes the length prefix once.
    static func decodeOutboundFrame(_ frameBytes: Data) -> WireFrame? {
        try? FrameCodec.decodeSingle(frameBytes, requireKnownType: true)
    }

    static func mapPairingFailure(_ failure: PairingFailure) -> PairingClientFailure {
        switch failure {
        case .rejected(let reason):
            return .rejected(reason)
        case .storageFailed:
            return .storageFailed
        case .badTag:
            return .badTag
        case .invalidKey:
            return .invalidKey
        case .malformed:
            return .malformed
        case .timeout, .expired:
            return .timeout
        case .cancelled:
            return .cancelled
        }
    }

    static func mapSignalFailureToPairingClientFailure(_ failure: SignalFailure) -> PairingClientFailure {
        switch failure {
        case .badTag:
            return .badTag
        case .malformed:
            return .malformed
        case .timeout:
            return .timeout
        case .unavailable, .plainBusy, .plainVersion, .notRecognised, .busy, .noCandidate, .internalError:
            return .unavailable
        case .cancelled:
            return .cancelled
        case .boundaryViolation:
            return .boundaryViolation
        }
    }
}

// MARK: - Production Client Pairing Codec (`PairingInitiator` Adapter)

/// Production client-side pairing codec wrapping `MicLinkCore.PairingInitiator`.
/// Retains the locally committed revision so lost `PairDone` delivery is reported as
/// `.completedUnconfirmedPairDone` rather than a failed local pairing, and distinguishes
/// local storage failure from advisory `PairReject`.
public actor CoreClientPairingCodec: SignalingClientPairingCodec {
    private var initiator: PairingInitiator
    private let clock: any SignalingClock

    /// Revision committed to the local `PairingStore` upon verifying `PairConfirmR`, if reached.
    public private(set) var committedRevision: UUID?

    public init(
        localID: DeviceID,
        localName: String,
        endpoint: PairingEndpoint,
        code: PairingCode,
        store: any PairingStore,
        clock: any SignalingClock = ContinuousSignalingClock(),
        random: any RandomSource = SystemRandomSource(),
        newRevision: @escaping @Sendable () -> UUID = UUID.init
    ) {
        self.initiator = PairingInitiator(
            localID: localID,
            localName: localName,
            endpoint: endpoint,
            code: code,
            store: store,
            random: random,
            newRevision: newRevision
        )
        self.clock = clock
    }

    public func encodePairInit() async -> Result<ClientOutboundFrame, SignalFailure> {
        switch initiator.start(nowMs: clock.nowMs()) {
        case .sendFrame(let frameBytes, let wait):
            guard let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                return .failure(.malformed)
            }
            return .success(ClientOutboundFrame(frame: frame, wait: wait))
        case .failed(.timeout):
            return .failure(.timeout)
        case .failed(.cancelled):
            return .failure(.cancelled)
        case .failed, .completed:
            return .failure(.malformed)
        }
    }

    public func handleServerFrame(_ frame: WireFrame, waitToken: UInt64) async -> ClientPairingAction {
        guard let activeWait = initiator.activeWait, activeWait.token == waitToken else {
            return .failed(.malformed)
        }
        switch initiator.receive(frame, nowMs: clock.nowMs()) {
        case .sendFrame(let frameBytes, let wait):
            guard let outbound = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                return .failed(.malformed)
            }
            return .sendAndContinue(outbound, wait: wait)
        case .completed(let revision, let pairDoneBytes):
            committedRevision = revision
            guard let doneFrame = CoreAdapterHelpers.decodeOutboundFrame(pairDoneBytes) else {
                // Local credential already committed at `revision`; still preserve it even if decoding failed.
                return .failed(.malformed)
            }
            return .commitAndSendPairDone(revision: revision, frame: doneFrame)
        case .failed(let failure):
            return .failed(CoreAdapterHelpers.mapPairingFailure(failure))
        }
    }

    public func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        _ = initiator.handleWaitTimeout(token: waitToken, nowMs: max(clock.nowMs(), deadlineMs))
    }
}

// MARK: - Production Client Session Codec (`SessionInitiator` Adapter)

/// Production client-side session codec wrapping one `MicLinkCore.SessionInitiator` per TCP stream.
/// Pins `idR` and `pinnedRevision`, verifies the pinned revision remains current before accepting
/// the authenticated Answer, and drives Core `FrameWait` deadlines.
public actor CoreClientSessionCodec: SignalingClientSessionCodec {
    private enum RevisionValidator {
        case store(any PairingStore)
        case predicate(@Sendable (UUID) -> Bool)
        case both(any PairingStore, @Sendable (UUID) -> Bool)
    }

    public nonisolated let pinnedRevision: UUID

    private var initiator: SessionInitiator
    private let validator: RevisionValidator
    private let clock: any SignalingClock

    /// Production initializer validating `pinnedPeer.revision` directly against `store`
    /// (fails closed when the revision is replaced, forgotten, or the store cannot be read).
    public init(
        localID: DeviceID,
        pinnedPeer: PeerRecord,
        store: any PairingStore,
        clock: any SignalingClock = ContinuousSignalingClock(),
        random: any RandomSource = SystemRandomSource()
    ) {
        self.pinnedRevision = pinnedPeer.revision
        self.initiator = SessionInitiator(localID: localID, pinnedPeer: pinnedPeer, random: random)
        self.validator = .store(store)
        self.clock = clock
    }

    /// Initializer validating `pinnedPeer.revision` via an explicit revision-currency predicate.
    public init(
        localID: DeviceID,
        pinnedPeer: PeerRecord,
        isRevisionCurrent: @escaping @Sendable (UUID) -> Bool,
        clock: any SignalingClock = ContinuousSignalingClock(),
        random: any RandomSource = SystemRandomSource()
    ) {
        self.pinnedRevision = pinnedPeer.revision
        self.initiator = SessionInitiator(localID: localID, pinnedPeer: pinnedPeer, random: random)
        self.validator = .predicate(isRevisionCurrent)
        self.clock = clock
    }

    /// Initializer validating `pinnedPeer.revision` against BOTH `store` and `isRevisionCurrent`
    /// (fails closed if either check rejects or `store.load()` throws).
    public init(
        localID: DeviceID,
        pinnedPeer: PeerRecord,
        store: any PairingStore,
        isRevisionCurrent: @escaping @Sendable (UUID) -> Bool,
        clock: any SignalingClock = ContinuousSignalingClock(),
        random: any RandomSource = SystemRandomSource()
    ) {
        self.pinnedRevision = pinnedPeer.revision
        self.initiator = SessionInitiator(localID: localID, pinnedPeer: pinnedPeer, random: random)
        self.validator = .both(store, isRevisionCurrent)
        self.clock = clock
    }

    public func encodeHello() async -> Result<ClientOutboundFrame, SignalFailure> {
        guard isPinnedRevisionStillCurrent() else {
            return .failure(.cancelled)
        }
        do {
            let result = try initiator.start(nowMs: clock.nowMs())
            switch result {
            case .sendHello(let frameBytes, let wait):
                guard let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                    return .failure(.malformed)
                }
                return .success(ClientOutboundFrame(frame: frame, wait: wait))
            }
        } catch let failure as SignalFailure {
            return .failure(failure)
        } catch {
            return .failure(.internalError)
        }
    }

    public func verifyChallenge(_ frame: WireFrame, waitToken: UInt64) async -> Result<Void, SignalFailure> {
        guard let activeWait = initiator.activeWait, activeWait.token == waitToken else {
            return .failure(.malformed)
        }
        switch initiator.receiveChallenge(frame, nowMs: clock.nowMs()) {
        case .readyForOffer:
            guard isPinnedRevisionStillCurrent() else {
                return .failure(.cancelled)
            }
            return .success(())
        case .failed(let failure):
            return .failure(failure)
        }
    }

    public func encodeOffer(session: UUID, sdp: Data) async -> Result<ClientOutboundFrame, SignalFailure> {
        guard isPinnedRevisionStillCurrent() else {
            return .failure(.cancelled)
        }
        switch initiator.buildOffer(session: session, sdp: sdp, nowMs: clock.nowMs()) {
        case .sendOffer(let frameBytes, let wait):
            guard let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                return .failure(.malformed)
            }
            return .success(ClientOutboundFrame(frame: frame, wait: wait))
        case .failed(let failure):
            return .failure(failure)
        }
    }

    public func verifyOfferReply(_ frame: WireFrame, waitToken: UInt64) async -> Result<Data, SignalFailure> {
        guard let activeWait = initiator.activeWait, activeWait.token == waitToken else {
            return .failure(.malformed)
        }
        switch initiator.receiveReply(frame, nowMs: clock.nowMs()) {
        case .answer(_, let sdp, let revision):
            guard revision == pinnedRevision, isPinnedRevisionStillCurrent() else {
                return .failure(.cancelled)
            }
            return .success(sdp)
        case .failed(let failure):
            return .failure(failure)
        }
    }

    public func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        _ = initiator.handleWaitTimeout(token: waitToken, nowMs: max(clock.nowMs(), deadlineMs))
    }

    private func isPinnedRevisionStillCurrent() -> Bool {
        switch validator {
        case .store(let store):
            guard let loaded = try? store.load() else { return false }
            return loaded.active.contains(where: { $0.revision == pinnedRevision })
        case .predicate(let check):
            return check(pinnedRevision)
        case .both(let store, let check):
            guard check(pinnedRevision), let loaded = try? store.load() else { return false }
            return loaded.active.contains(where: { $0.revision == pinnedRevision })
        }
    }
}

// MARK: - Production Credential Executor & Session Server Exchange

/// Callbacks emitted by `CoreCredentialExecutor` synchronously on the credential executor
/// when credentials are staged, promoted, replaced, expired, revoked, evicted, stopped, or fail storage.
public struct CoreServerCallbacks: Sendable {
    public var onCodeExpired: (@Sendable (_ codeToken: UInt64) -> Void)?
    public var onCodeVoided: (@Sendable (_ codeToken: UInt64) -> Void)?
    public var onStagedPending: (@Sendable (_ codeToken: UInt64, _ revision: UUID, _ expires: Date) -> Void)?
    public var onPendingExpired: (@Sendable (_ revision: UUID) -> Void)?
    public var onPromoted: (@Sendable (_ revision: UUID, _ invalidatedRevisions: [UUID]) -> Void)?
    public var onForgot: (@Sendable (_ revision: UUID, _ cancelledCodeToken: UInt64?, _ invalidatedRevisions: [UUID]) -> Void)?
    /// Synchronously delivered after every active credential change (promotion, replacement, or revocation)
    /// inside the same serialized transaction that invalidated affected tickets, writes, and exchanges.
    public var onCredentialChanged: (@Sendable (_ activeRevision: UUID?, _ invalidatedRevisions: [UUID]) -> Void)?
    public var onStorageFailed: (@Sendable (_ error: String) -> Void)?
    public var onPeerEvicted: (@Sendable (_ remoteAddress: String) -> Void)?
    public var onStopped: (@Sendable () -> Void)?
    public var onOffer: (@Sendable (
        _ linkID: UUID,
        _ ticket: UUID,
        _ peer: DeviceID,
        _ revision: UUID,
        _ session: UUID,
        _ boundary: LinkBoundary,
        _ sdp: Data
    ) -> Void)?
    public var onTicketCancelled: (@Sendable (_ linkID: UUID, _ ticket: UUID) -> Void)?
    /// remote mute: invoked when a session `Hello` is refused for protocol version mismatch
    /// so the Mac UI displays `"Update SkyMic on both devices"`.
    public var onVersionMismatch: (@Sendable () -> Void)?

    public init(
        onCodeExpired: (@Sendable (UInt64) -> Void)? = nil,
        onCodeVoided: (@Sendable (UInt64) -> Void)? = nil,
        onStagedPending: (@Sendable (UInt64, UUID, Date) -> Void)? = nil,
        onPendingExpired: (@Sendable (UUID) -> Void)? = nil,
        onPromoted: (@Sendable (UUID, [UUID]) -> Void)? = nil,
        onForgot: (@Sendable (UUID, UInt64?, [UUID]) -> Void)? = nil,
        onCredentialChanged: (@Sendable (UUID?, [UUID]) -> Void)? = nil,
        onStorageFailed: (@Sendable (String) -> Void)? = nil,
        onPeerEvicted: (@Sendable (String) -> Void)? = nil,
        onStopped: (@Sendable () -> Void)? = nil,
        onOffer: (@Sendable (UUID, UUID, DeviceID, UUID, UUID, LinkBoundary, Data) -> Void)? = nil,
        onTicketCancelled: (@Sendable (UUID, UUID) -> Void)? = nil,
        onVersionMismatch: (@Sendable () -> Void)? = nil
    ) {
        self.onCodeExpired = onCodeExpired
        self.onCodeVoided = onCodeVoided
        self.onStagedPending = onStagedPending
        self.onPendingExpired = onPendingExpired
        self.onPromoted = onPromoted
        self.onForgot = onForgot
        self.onCredentialChanged = onCredentialChanged
        self.onStorageFailed = onStorageFailed
        self.onPeerEvicted = onPeerEvicted
        self.onStopped = onStopped
        self.onOffer = onOffer
        self.onTicketCancelled = onTicketCancelled
        self.onVersionMismatch = onVersionMismatch
    }
}

/// Guarantees local credential revisions are never reused across `replaceCredential`
/// and `PairingResponder` staging, even when an injected `newRevision` generator attempts
/// to collide with an active, pending, or previously seen revision.
private final class RevisionAllocator: @unchecked Sendable {
    private let lock = NSLock()
    private var usedRevisions: Set<UUID> = []
    private let generator: @Sendable () -> UUID

    init(generator: @escaping @Sendable () -> UUID) {
        self.generator = generator
    }

    func recordUsed(_ revision: UUID) {
        lock.lock()
        usedRevisions.insert(revision)
        lock.unlock()
    }

    func recordUsed<S: Sequence>(_ revisions: S) where S.Element == UUID {
        lock.lock()
        for rev in revisions {
            usedRevisions.insert(rev)
        }
        lock.unlock()
    }

    func allocateFresh(avoiding extra: Set<UUID> = []) -> UUID {
        for _ in 0..<64 {
            let candidate = generator()
            if tryClaim(candidate, avoiding: extra) {
                return candidate
            }
        }
        while true {
            let candidate = UUID()
            if tryClaim(candidate, avoiding: extra) {
                return candidate
            }
        }
    }

    private func tryClaim(_ candidate: UUID, avoiding extra: Set<UUID>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !extra.contains(candidate), !usedRevisions.contains(candidate) else {
            return false
        }
        usedRevisions.insert(candidate)
        return true
    }
}

/// Private `PairingStore` wrapper owned by `CoreCredentialExecutor` that captures genuine storage
/// failures thrown during synchronous Core responder steps (`SessionResponder`, `PairingResponder`)
/// so failed pending promotions on Offer and session store reads always fire `onStorageFailed`
/// while preserving silent wire closure. Also records every observed revision so revisions are never reused.
private final class StorageErrorObservingStore: PairingStore, @unchecked Sendable {
    private let underlying: any PairingStore
    private let revisionAllocator: RevisionAllocator
    private let lock = NSLock()
    private var lastError: (operation: String, message: String)?

    init(_ underlying: any PairingStore, revisionAllocator: RevisionAllocator) {
        self.underlying = underlying
        self.revisionAllocator = revisionAllocator
    }

    func resetObservedError() {
        lock.lock()
        lastError = nil
        lock.unlock()
    }

    func takeObservedError() -> (operation: String, message: String)? {
        lock.lock()
        defer { lock.unlock() }
        let err = lastError
        lastError = nil
        return err
    }

    private func recordIfStorageError(_ error: Error, operation: String) {
        if let storeErr = error as? PairingStoreError {
            switch storeErr {
            case .pendingExpired, .pendingRevisionMismatch:
                // Expected logical state transitions, not storage errors.
                return
            case .corruptedData, .invalidRecord, .storageFailure:
                break
            }
        }
        lock.lock()
        lastError = (operation, "\(error)")
        lock.unlock()
    }

    func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
        do {
            let loaded = try underlying.load()
            revisionAllocator.recordUsed(loaded.active.map(\.revision))
            if let pending = loaded.pending {
                revisionAllocator.recordUsed(pending.revision)
            }
            return loaded
        } catch {
            recordIfStorageError(error, operation: "load")
            throw error
        }
    }

    func stage(_ record: PeerRecord, expires: Date) throws {
        do {
            try underlying.stage(record, expires: expires)
            revisionAllocator.recordUsed(record.revision)
        } catch {
            recordIfStorageError(error, operation: "stage")
            throw error
        }
    }

    func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord {
        do {
            let promoted = try underlying.promote(pendingRevision: pendingRevision, now: now)
            revisionAllocator.recordUsed(promoted.revision)
            return promoted
        } catch {
            recordIfStorageError(error, operation: "promote")
            throw error
        }
    }

    func replaceLocal(_ record: PeerRecord) throws {
        do {
            try underlying.replaceLocal(record)
            revisionAllocator.recordUsed(record.revision)
        } catch {
            recordIfStorageError(error, operation: "replaceLocal")
            throw error
        }
    }

    @discardableResult
    func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult {
        do {
            let result = try underlying.remove(revision: revision, clearPending: clearPending)
            if result.didRemove {
                revisionAllocator.recordUsed(revision)
            }
            return result
        } catch {
            recordIfStorageError(error, operation: "remove")
            throw error
        }
    }
}

/// Serializes all `PairingStore` reads/mutations, `PairingResponder` admission and code lifecycle,
/// `ChallengeRegistry` session exchanges, `SessionResponder` final commit checks, and tailnet
/// membership / admission authority state on one actor executor.
///
/// Exposes NO mutable `PairingStore` and NO general execution escape hatch. Every public operation
/// is a complete transaction (`pairStep`, `acceptOffer`, `commitAnswer`, `reject`, `revokeDevice`,
/// `replaceCredential`, `evictPeer`, `closeConnection`, `stop`) that invalidates all affected
/// tickets, queued writes, and exchanges and delivers notifications synchronously before returning.
public actor CoreCredentialExecutor: SignalingAdmissionAuthority {
    public let localID: DeviceID
    public let localName: String
    private let revisionAllocator: RevisionAllocator
    private let observedStore: StorageErrorObservingStore
    private var store: any PairingStore { observedStore }
    private let challenges: ChallengeRegistry
    public let clock: any SignalingClock
    private let wallClock: @Sendable () -> Date
    private let random: any RandomSource
    private let callbacks: CoreServerCallbacks

    private struct TrackedPendingExpiry {
        let revision: UUID
        let expires: Date
    }

    private var admissionCore = AdmissionAuthorityCore()
    private var pairingResponder: PairingResponder
    private var pairingCloseHandlers: [UUID: @Sendable () -> Void] = [:]
    private var pairingWaitTokens: [UUID: UInt64] = [:]
    private var codeExpiryTask: Task<Void, Never>?
    private var pendingExpiryTask: Task<Void, Never>?
    private var pendingExpiry: TrackedPendingExpiry?
    private var needsPendingRestoreFromStore = false
    private var needsAuthoritativeBootstrapSync = false
    private var lastKnownActiveRevision: UUID?
    private var credentialSyncSequence: UInt64 = 0
    private let pendingExpiryRetryDelayMs: UInt64

    private var sessionResponders: [UUID: SessionResponder] = [:]
    private var sessionMatchedRevisions: [UUID: UUID] = [:]
    private var sessionSnapshottedRevisions: [UUID: Set<UUID>] = [:]

    /// Internal diagnostics for testing exchange lifecycle cleanup.
    internal var registeredPairingExchangeCount: Int { pairingCloseHandlers.count }
    internal var registeredOpenExchangeCount: Int { admissionCore.openExchanges.count }

    public init(
        localID: DeviceID,
        localName: String,
        store: any PairingStore,
        challenges: ChallengeRegistry = ChallengeRegistry(),
        clock: any SignalingClock = ContinuousSignalingClock(),
        wallClock: @escaping @Sendable () -> Date = Date.init,
        random: any RandomSource = SystemRandomSource(),
        newRevision: @escaping @Sendable () -> UUID = UUID.init,
        pendingExpiryRetryDelayMs: UInt64 = 1_000,
        callbacks: CoreServerCallbacks = CoreServerCallbacks()
    ) {
        self.localID = localID
        self.localName = localName
        let allocator = RevisionAllocator(generator: newRevision)
        self.revisionAllocator = allocator
        let observed = StorageErrorObservingStore(store, revisionAllocator: allocator)
        self.observedStore = observed
        self.challenges = challenges
        self.clock = clock
        self.wallClock = wallClock
        self.random = random
        self.callbacks = callbacks
        self.pendingExpiryRetryDelayMs = max(10, pendingExpiryRetryDelayMs)
        self.pairingResponder = PairingResponder(
            localID: localID,
            localName: localName,
            store: observed,
            random: random,
            newRevision: { allocator.allocateFresh() }
        )

        // Restore any persisted pending credential expiry tracking from store during initialization
        // (and record all persisted active/pending revisions so they can never be reused).
        var shouldBootstrapTimer = false
        do {
            let loaded = try observed.load()
            self.lastKnownActiveRevision = loaded.active.first?.revision
            if let pending = loaded.pending, let expiry = loaded.expiry {
                self.pendingExpiry = TrackedPendingExpiry(revision: pending.revision, expires: expiry)
                shouldBootstrapTimer = true
            }
        } catch {
            self.needsPendingRestoreFromStore = true
            self.needsAuthoritativeBootstrapSync = true
            callbacks.onStorageFailed?("Pending credential restore failed: \(error)")
            shouldBootstrapTimer = true
        }
        if shouldBootstrapTimer {
            Task { [weak self] in
                await self?.startRestoredPendingExpiryTimerIfNeeded()
            }
        }
    }

    deinit {
        codeExpiryTask?.cancel()
        pendingExpiryTask?.cancel()
    }

    /// Read-only metadata snapshot of active and pending credentials (never exposes raw keys or mutable store).
    public func credentialSummary() throws -> CredentialSummary {
        do {
            let loaded = try store.load()
            let active = loaded.active.first
            return CredentialSummary(
                activeRevision: active?.revision,
                activePeerID: active?.id,
                activePeerName: active?.name,
                pendingRevision: loaded.pending?.revision,
                pendingExpiry: loaded.expiry
            )
        } catch {
            callbacks.onStorageFailed?("Credential summary load failed: \(error)")
            throw error
        }
    }

    /// Sequenced metadata snapshot of active and pending credentials so UI actors can drop stale updates.
    public func sequencedCredentialSummary() throws -> (sequence: UInt64, summary: CredentialSummary) {
        let summary = try credentialSummary()
        credentialSyncSequence &+= 1
        return (credentialSyncSequence, summary)
    }

    /// Serialized bootstrap / recovery sync: distinguishes Keychain read failure from
    /// an empty store, retries through the serialized executor on failure, and synchronously
    /// publishes the loaded authoritative active revision via `onCredentialChanged` before returning.
    @discardableResult
    public func syncAuthoritativeCredential() throws -> (sequence: UInt64, summary: CredentialSummary) {
        do {
            let loaded = try store.load()
            let active = loaded.active.first
            needsPendingRestoreFromStore = false
            needsAuthoritativeBootstrapSync = false
            lastKnownActiveRevision = active?.revision
            let expiredPendingRevision = reconcileTrackedPendingExpiry(
                loadedPending: loaded.pending,
                loadedExpiry: loaded.expiry,
                rearmExistingIfRunning: false
            )
            credentialSyncSequence &+= 1
            let seq = credentialSyncSequence
            callbacks.onCredentialChanged?(active?.revision, [])
            if let expiredPendingRevision {
                callbacks.onPendingExpired?(expiredPendingRevision)
            }
            let summary = CredentialSummary(
                activeRevision: active?.revision,
                activePeerID: active?.id,
                activePeerName: active?.name,
                pendingRevision: loaded.pending?.revision,
                pendingExpiry: loaded.expiry
            )
            return (seq, summary)
        } catch {
            needsAuthoritativeBootstrapSync = true
            needsPendingRestoreFromStore = true
            callbacks.onStorageFailed?("Credential bootstrap load failed: \(error)")
            if pendingExpiryTask == nil {
                armPendingRestoreRetryTimer()
            }
            throw error
        }
    }

    /// True while a launch/bootstrap Keychain read failure has not yet been recovered.
    public var hasPendingAuthoritativeBootstrapSync: Bool {
        needsAuthoritativeBootstrapSync
    }

    // MARK: - SignalingAdmissionAuthority (Serialized on Credential Executor)

    public var pendingTicketCount: Int {
        admissionCore.offerTickets.count
    }

    var inFlightPeerRefreshSubscriberCount: Int {
        admissionCore.inFlightPeerRefresh?.request.activeSubscriberCount ?? 0
    }

    func attachListenerHooks(_ hooks: AdmissionAuthorityListenerHooks?) {
        admissionCore.listenerHooks = hooks
    }

    func beginIdentityQuery(reconcileGeneration: UInt64? = nil) -> UInt64 {
        admissionCore.beginIdentityQuery(reconcileGeneration: reconcileGeneration)
    }

    func installReconcileIdentity(generation: UInt64, identity: TailscaleIdentity) -> AdmissionIdentityInstallOutcome {
        let (outcome, evicted) = admissionCore.installReconcileIdentity(generation: generation, identity: identity)
        applyEvictions(evicted, notifyTicketCancellation: true)
        return outcome
    }

    func installIdentityFailure(generation: UInt64) -> AdmissionFailureInstallOutcome {
        let (outcome, evicted) = admissionCore.installIdentityFailure(generation: generation)
        applyEvictions(evicted, notifyTicketCancellation: true)
        return outcome
    }

    func invalidateIdentityUnconditionally(reconcileGeneration: UInt64? = nil) {
        let (applied, evicted) = admissionCore.invalidateIdentityUnconditionally(
            reconcileGeneration: reconcileGeneration
        )
        if applied {
            applyEvictions(evicted, notifyTicketCancellation: true)
        }
    }

    func activateListener(
        generation: UInt64,
        reconcileGeneration: UInt64? = nil,
        target: SignalingBoundTarget
    ) -> Bool {
        let (activated, evicted) = admissionCore.activateListener(
            generation: generation,
            reconcileGeneration: reconcileGeneration,
            target: target
        )
        if activated {
            applyEvictions(evicted, notifyTicketCancellation: true)
            checkPendingExpiryIfNeeded()
        }
        return activated
    }

    func markListenerStopped(
        newListenerGeneration: UInt64,
        reconcileGeneration: UInt64? = nil,
        invalidateIdentity: Bool,
        notifyTicketCancellation: Bool
    ) async {
        let (applied, evicted) = admissionCore.markListenerStopped(
            newListenerGeneration: newListenerGeneration,
            reconcileGeneration: reconcileGeneration,
            invalidateIdentity: invalidateIdentity
        )
        if applied {
            applyEvictions(evicted, notifyTicketCancellation: notifyTicketCancellation)
        }
    }

    func isListenerActive(generation: UInt64, target: SignalingBoundTarget) -> Bool {
        admissionCore.isListenerActive(generation: generation, target: target)
    }

    func currentInstalledIdentity() -> TailscaleIdentity? {
        admissionCore.currentIdentity
    }

    func isBoundaryValid(_ boundary: LinkBoundary) -> Bool {
        admissionCore.isBoundaryValid(boundary)
    }

    func isPeerCurrentlyAllowed(
        remoteIP: String,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64
    ) -> Bool {
        admissionCore.isPeerCurrentlyAllowed(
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
        admissionCore.beginOrJoinPeerRefresh(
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
        let (outcome, evicted) = admissionCore.completePeerRefresh(
            generation: generation,
            result: result,
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration
        )
        applyEvictions(evicted, notifyTicketCancellation: true)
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
        // Production `CoreSessionServerExchange` registers tickets atomically inside `acceptSessionOffer`.
        guard admissionCore.isPeerCurrentlyAllowed(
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
        admissionCore.registerOfferTicket(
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
        deliverOffer(
            linkID: linkID,
            ticket: ticket,
            peer: offer.peer,
            revision: offer.revision,
            session: offer.session,
            boundary: boundary,
            sdp: offer.sdp
        )
        return true
    }

    private func deliverOffer(
        linkID: UUID,
        ticket: UUID,
        peer: DeviceID,
        revision: UUID,
        session: UUID,
        boundary: LinkBoundary,
        sdp: Data
    ) {
        if let hook = admissionCore.listenerHooks?.onOffer {
            hook(linkID, ticket, peer, revision, session, boundary, sdp)
        } else {
            callbacks.onOffer?(linkID, ticket, peer, revision, session, boundary, sdp)
        }
    }

    private func deliverTicketCancelled(linkID: UUID, ticket: UUID) {
        if let hook = admissionCore.listenerHooks?.onTicketCancelled {
            hook(linkID, ticket)
        } else {
            callbacks.onTicketCancelled?(linkID, ticket)
        }
    }

    private func applyEvictions(
        _ batch: AdmissionAuthorityCore.EvictionBatch,
        notifyTicketCancellation: Bool
    ) {
        let hooks = admissionCore.listenerHooks

        for write in batch.writes {
            write.connection.close()
            hooks?.onConnectionReleased(write.connectionID)
        }

        for entry in batch.exchanges {
            switch entry.kind {
            case .pairing:
                pairingCloseHandlers.removeValue(forKey: entry.exchangeID)
                if let waitTok = pairingWaitTokens.removeValue(forKey: entry.exchangeID) {
                    let actions = pairingResponder.abort(
                        exchangeID: entry.exchangeID,
                        waitToken: waitTok,
                        nowMs: clock.nowMs()
                    )
                    _ = processPairingActions(actions, currentExchangeID: nil)
                }
            case .session:
                if var responder = sessionResponders.removeValue(forKey: entry.exchangeID) {
                    responder.close()
                }
                sessionMatchedRevisions.removeValue(forKey: entry.exchangeID)
                sessionSnapshottedRevisions.removeValue(forKey: entry.exchangeID)
            }
            entry.closeConnection()
            hooks?.onEvictConnection(entry.exchangeID)
        }

        for held in batch.tickets {
            held.connection.stopDisconnectWatch()
            if var responder = sessionResponders.removeValue(forKey: held.exchangeID) {
                responder.close()
            }
            sessionMatchedRevisions.removeValue(forKey: held.exchangeID)
            sessionSnapshottedRevisions.removeValue(forKey: held.exchangeID)
            held.connection.close()
            hooks?.onConnectionReleased(held.exchangeID)
            if notifyTicketCancellation {
                deliverTicketCancelled(linkID: held.linkID, ticket: held.ticket)
            }
        }
    }

    /// Immediately invalidates all held Offer tickets, queued reply writes, and open session
    /// exchanges whose snapshotted revisions were all replaced or revoked, inside the same
    /// serialized step BEFORE returning or accepting any other event.
    private func invalidateRevisionsImmediately(
        _ revisions: Set<UUID>,
        excludingExchangeID: UUID? = nil
    ) {
        guard !revisions.isEmpty else { return }
        let hooks = admissionCore.listenerHooks
        let (evictedTickets, evictedWrites) = admissionCore.invalidateRevisions(revisions)

        for write in evictedWrites {
            write.connection.close()
            hooks?.onConnectionReleased(write.connectionID)
        }

        for held in evictedTickets {
            held.connection.stopDisconnectWatch()
            let rejectFrame: WireFrame?
            if var responder = sessionResponders.removeValue(forKey: held.exchangeID),
               case .rejectPlain(_, let frameBytes) = responder.commitPlainReject(reason: .notRecognised)
            {
                rejectFrame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes)
            } else {
                rejectFrame = nil
            }
            sessionMatchedRevisions.removeValue(forKey: held.exchangeID)
            sessionSnapshottedRevisions.removeValue(forKey: held.exchangeID)

            let conn = held.connection
            let connID = held.exchangeID
            let releaseHook = hooks?.onConnectionReleased
            if let rejectFrame {
                admissionCore.registerInFlightWrite(
                    AdmissionAuthorityCore.InFlightWriteEntry(
                        connectionID: connID,
                        remoteAddress: held.boundary.remoteAddress,
                        revision: nil,
                        listenerGeneration: held.listenerGeneration,
                        connection: conn
                    )
                )
                conn.enqueueWriteFrame(
                    rejectFrame,
                    isFinal: true,
                    timeoutMs: Timing.frameWaitTimeoutMs
                ) { [weak self] _ in
                    conn.close()
                    releaseHook?(connID)
                    if let self {
                        Task { await self.finishInFlightWrite(connectionID: connID) }
                    }
                }
            } else {
                conn.close()
                releaseHook?(connID)
            }
            deliverTicketCancelled(linkID: held.linkID, ticket: held.ticket)
        }

        // Also immediately revoke and close any open session exchange awaiting Offer whose
        // snapshotted eligible revisions were ALL invalidated by this credential change.
        let snapshotEntries = Array(sessionSnapshottedRevisions)
        for (exID, snapRevs) in snapshotEntries {
            guard exID != excludingExchangeID else { continue }
            let remaining = snapRevs.subtracting(revisions)
            if remaining.isEmpty {
                sessionSnapshottedRevisions.removeValue(forKey: exID)
                sessionMatchedRevisions.removeValue(forKey: exID)
                if var responder = sessionResponders.removeValue(forKey: exID) {
                    responder.close()
                }
                let removed = admissionCore.removeOpenExchange(exchangeID: exID)
                removed?.closeConnection()
                hooks?.onEvictConnection(exID)
            } else {
                sessionSnapshottedRevisions[exID] = remaining
            }
        }
    }

    /// Opens an exchange serialized on the admission authority.
    /// Strictly requires an active listener generation, valid installed Tailscale identity,
    /// matching bound target, and allowed peer membership — fails closed otherwise (never issues
    /// standalone tokens).
    public func openExchange(
        exchangeID: UUID,
        kind: SignalingExchangeKind,
        boundary: LinkBoundary,
        closeConnection: @escaping @Sendable () -> Void
    ) -> (admitted: Bool, token: ExchangeAdmissionToken?) {
        guard let token = admissionCore.registerOpenExchange(
            exchangeID: exchangeID,
            kind: kind,
            boundary: boundary,
            closeConnection: closeConnection
        ) else {
            return (false, nil)
        }
        if kind == .pairing {
            pairingCloseHandlers[exchangeID] = closeConnection
        } else {
            createSessionResponder(exchangeID: exchangeID)
        }
        return (true, token)
    }

    /// Internal test-only helper for standalone exchange admission without an active listener.
    internal func openStandaloneExchangeForTesting(
        exchangeID: UUID,
        kind: SignalingExchangeKind,
        boundary: LinkBoundary,
        closeConnection: @escaping @Sendable () -> Void
    ) -> ExchangeAdmissionToken {
        let token = admissionCore.registerStandaloneOpenExchange(
            exchangeID: exchangeID,
            kind: kind,
            boundary: boundary,
            closeConnection: closeConnection
        )
        if kind == .pairing {
            pairingCloseHandlers[exchangeID] = closeConnection
        } else {
            createSessionResponder(exchangeID: exchangeID)
        }
        return token
    }

    private func isExchangeAuthorized(exchangeID: UUID, token: ExchangeAdmissionToken?) -> Bool {
        guard let token else { return false }
        return admissionCore.authorizeExchange(exchangeID: exchangeID, token: token) != nil
    }

    private func cleanupUnauthorizedPairingExchange(exchangeID: UUID, token: ExchangeAdmissionToken?) {
        if let token {
            _ = admissionCore.removeOpenExchange(exchangeID: exchangeID, token: token)
        } else {
            _ = admissionCore.removeOpenExchange(exchangeID: exchangeID)
        }
        pairingCloseHandlers.removeValue(forKey: exchangeID)
        pairingWaitTokens.removeValue(forKey: exchangeID)
    }

    private func cleanupUnauthorizedSessionExchange(exchangeID: UUID, token: ExchangeAdmissionToken?) {
        if let token {
            _ = admissionCore.removeOpenExchange(exchangeID: exchangeID, token: token)
        } else {
            _ = admissionCore.removeOpenExchange(exchangeID: exchangeID)
        }
        if var responder = sessionResponders.removeValue(forKey: exchangeID) {
            responder.close()
        }
        sessionMatchedRevisions.removeValue(forKey: exchangeID)
        sessionSnapshottedRevisions.removeValue(forKey: exchangeID)
    }

    // MARK: - Pairing Code & Responder Lifecycle

    public var hasActivePairingCode: Bool { pairingResponder.hasActiveCode }
    public var activePairingCodeInfo: ActivePairingCodeInfo? { pairingResponder.activeCodeInfo }
    public var activePairingExchangeID: UUID? { pairingResponder.activeExchangeID }
    public var currentPairingTotalFailures: Int { pairingResponder.currentTotalFailures }

    public func pairingFailureCount(forSource source: String) -> Int {
        pairingResponder.failureCount(forSource: source)
    }

    public func isPairingSourceIgnored(_ source: String) -> Bool {
        pairingResponder.isSourceIgnored(source)
    }

    /// Issues a new pairing code, immediately closing any prior unfinished pairing TCP exchange
    /// and arming the code-expiry timer.
    public func issuePairingCode(explicitCode: PairingCode? = nil) throws -> ActivePairingCodeInfo {
        let now = clock.nowMs()
        let (info, actions) = try pairingResponder.issueCode(nowMs: now, explicitCode: explicitCode)
        _ = processPairingActions(actions, currentExchangeID: nil)
        armCodeExpiryTimer(codeToken: info.token, expiresAtMs: info.expiresAtMs)
        return info
    }

    /// Cancels the active pairing code and immediately closes any unfinished pairing TCP exchange.
    public func cancelPairingCode() {
        codeExpiryTask?.cancel()
        codeExpiryTask = nil
        let actions = pairingResponder.cancelCode()
        _ = processPairingActions(actions, currentExchangeID: nil)
    }

    /// Handles a scheduled code-expiry callback (ignores stale code tokens).
    public func handlePairingCodeExpiry(codeToken: UInt64) {
        let actions = pairingResponder.handleCodeExpiry(codeToken: codeToken, nowMs: clock.nowMs())
        _ = processPairingActions(actions, currentExchangeID: nil)
    }

    /// Evaluates code expiry, active pairing frame wait deadlines, and staged pending expiry.
    public func tickPairing() {
        let actions = pairingResponder.tick(nowMs: clock.nowMs())
        _ = processPairingActions(actions, currentExchangeID: nil)
        checkPendingExpiryIfNeeded()
    }

    /// Revoke device transaction (explicit forget): conditionally removes `revision`, cancels active
    /// pairing code and all live pairing exchanges, clears any associated pending replacement in the
    /// same store transaction, immediately invalidates all affected tickets, queued writes, and open
    /// exchanges, and synchronously delivers `onForgot` + `onCredentialChanged` before returning.
    public func revokeDevice(revision: UUID) throws -> PairingForgetOutcome {
        let before: (active: [PeerRecord], pending: PeerRecord?, expiry: Date?)
        do {
            before = try store.load()
        } catch {
            callbacks.onStorageFailed?("Credential revocation load failed: \(error)")
            throw error
        }

        let outcome: PairingForgetOutcome
        do {
            outcome = try pairingResponder.forget(revision: revision)
        } catch {
            callbacks.onStorageFailed?("Credential revocation failed: \(error)")
            throw error
        }

        if case .removed(let removedRev, let remainingActiveRevision, let cancelledExchangeID, let cancelledCodeToken) = outcome {
            if cancelledCodeToken != nil {
                codeExpiryTask?.cancel()
                codeExpiryTask = nil
            }
            cancelPendingExpiryTimer()
            if let cancelledExchangeID {
                closeRegisteredPairingExchange(cancelledExchangeID)
            }
            // Cancel and revoke any remaining open pairing exchanges since pairing was cancelled.
            abortAndCloseAllPairingExchanges()

            var invalidated: Set<UUID> = [removedRev]
            let wasActive = before.active.contains(where: { $0.revision == removedRev })
            if wasActive, let pendingBefore = before.pending?.revision {
                invalidated.insert(pendingBefore)
            }
            invalidateRevisionsImmediately(invalidated)

            needsAuthoritativeBootstrapSync = false
            lastKnownActiveRevision = remainingActiveRevision
            credentialSyncSequence &+= 1
            callbacks.onForgot?(removedRev, cancelledCodeToken, Array(invalidated))
            callbacks.onCredentialChanged?(remainingActiveRevision, Array(invalidated))
        }
        return outcome
    }

    /// Replace credential transaction: allocates a fresh, never-reused revision inside the serialized
    /// transaction, atomically replaces the active credential (clearing any pending replacement),
    /// cancels active pairing code and aborts/closes all open pairing exchanges, immediately invalidates
    /// all held Offer tickets, queued reply writes, and open session exchanges belonging to prior
    /// revisions, synchronously delivers `onPromoted` and `onCredentialChanged`, and returns the fresh revision.
    @discardableResult
    public func replaceCredential(
        id: DeviceID,
        name: String,
        key: Data,
        endpoint: String? = nil
    ) throws -> UUID {
        let before: (active: [PeerRecord], pending: PeerRecord?, expiry: Date?)
        do {
            before = try store.load()
        } catch {
            callbacks.onStorageFailed?("Credential replacement load failed: \(error)")
            throw error
        }

        var invalidatedList: [UUID] = []
        var invalidatedSet: Set<UUID> = []
        for prior in before.active {
            if invalidatedSet.insert(prior.revision).inserted {
                invalidatedList.append(prior.revision)
            }
        }
        if let pending = before.pending {
            if invalidatedSet.insert(pending.revision).inserted {
                invalidatedList.append(pending.revision)
            }
        }
        revisionAllocator.recordUsed(invalidatedSet)

        let freshRevision = revisionAllocator.allocateFresh(avoiding: invalidatedSet)
        guard let record = PeerRecord(
            id: id,
            revision: freshRevision,
            name: name,
            key: key,
            endpoint: endpoint
        ) else {
            callbacks.onStorageFailed?("Credential replacement failed: \(PairingStoreError.invalidRecord)")
            throw PairingStoreError.invalidRecord
        }

        do {
            try store.replaceLocal(record)
        } catch {
            callbacks.onStorageFailed?("Credential replacement failed: \(error)")
            throw error
        }

        cancelPendingExpiryTimer()
        cancelAllPairing()
        invalidateRevisionsImmediately(invalidatedSet)
        needsAuthoritativeBootstrapSync = false
        lastKnownActiveRevision = freshRevision
        credentialSyncSequence &+= 1
        callbacks.onPromoted?(freshRevision, invalidatedList)
        callbacks.onCredentialChanged?(freshRevision, invalidatedList)
        return freshRevision
    }

    /// Evict peer transaction: removes `remoteAddress` from the installed tailnet identity (if present),
    /// revokes and aborts all open pairing and session exchanges from `remoteAddress`, cancels all held
    /// Offer tickets (synchronously delivering `onTicketCancelled`), closes all queued reply writes,
    /// closes their connections, and synchronously delivers `onPeerEvicted` before returning.
    public func evictPeer(_ remoteAddress: String) {
        let evicted = admissionCore.evictPeer(remoteAddress)
        applyEvictions(evicted, notifyTicketCancellation: true)
        callbacks.onPeerEvicted?(remoteAddress)
    }

    /// Complete stop transaction: advances listener generation, marks listener stopped, cancels active
    /// pairing code and timers, revokes and aborts all open pairing and session exchanges, cancels all
    /// held Offer tickets (synchronously delivering `onTicketCancelled` when `notifyTicketCancellation`
    /// is true), closes all queued reply writes, optionally invalidates tailnet identity, closes all
    /// connections, and synchronously delivers `onStopped` before returning.
    public func stop(
        invalidateIdentity: Bool = true,
        notifyTicketCancellation: Bool = false
    ) {
        codeExpiryTask?.cancel()
        codeExpiryTask = nil
        pendingExpiryTask?.cancel()
        pendingExpiryTask = nil
        let cancelActions = pairingResponder.cancelCode()
        _ = processPairingActions(cancelActions, currentExchangeID: nil)

        let stoppedGen = admissionCore.listenerGeneration
        let (_, evicted) = admissionCore.markListenerStopped(
            newListenerGeneration: stoppedGen,
            invalidateIdentity: invalidateIdentity
        )
        applyEvictions(evicted, notifyTicketCancellation: notifyTicketCancellation)
        abortAndCloseAllPairingExchanges()

        let remainingSessions = Array(sessionResponders.keys)
        for exID in remainingSessions {
            cleanupUnauthorizedSessionExchange(exchangeID: exID, token: nil)
        }
        admissionCore.listenerHooks?.onAuthorityStopped?(stoppedGen)
        callbacks.onStopped?()
    }

    /// Cancels active pairing and immediately closes every live pairing connection (e.g. on sleep/quit).
    public func cancelAllPairing() {
        codeExpiryTask?.cancel()
        codeExpiryTask = nil
        let actions = pairingResponder.cancelCode()
        _ = processPairingActions(actions, currentExchangeID: nil)
        abortAndCloseAllPairingExchanges()
    }

    private func abortAndCloseAllPairingExchanges() {
        let hooks = admissionCore.listenerHooks
        let pairingIDs = Array(Set(pairingCloseHandlers.keys).union(pairingWaitTokens.keys))
        for exID in pairingIDs {
            let close = pairingCloseHandlers.removeValue(forKey: exID)
            let waitTok = pairingWaitTokens.removeValue(forKey: exID)
            let removed = admissionCore.removeOpenExchange(exchangeID: exID)
            if let waitTok {
                let actions = pairingResponder.abort(
                    exchangeID: exID,
                    waitToken: waitTok,
                    nowMs: clock.nowMs()
                )
                _ = processPairingActions(actions, currentExchangeID: nil)
            }
            removed?.closeConnection()
            if removed == nil {
                close?()
            }
            hooks?.onEvictConnection(exID)
        }
    }

    // MARK: - Pairing Exchange Step & Frame Dispatch

    /// Pair step transaction: validates the exchange admission token and processes one pairing wire frame
    /// (`PairInit` when `waitToken == nil`, `PairConfirmI` or `PairDone` when `waitToken != nil`).
    /// On staging, arms pending expiry and reports `onStagedPending`; on promotion, immediately
    /// invalidates prior-revision tickets, queued writes, and exchanges and reports `onPromoted` +
    /// `onCredentialChanged` before returning.
    public func pairStep(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        source: String,
        frame: WireFrame,
        waitToken: UInt64?
    ) -> ServerStepAction {
        if let waitToken {
            return pairingReceiveFrame(
                exchangeID: exchangeID,
                token: token,
                waitToken: waitToken,
                frame: frame
            )
        } else {
            return pairingAdmit(
                exchangeID: exchangeID,
                token: token,
                source: source,
                frame: frame
            )
        }
    }

    func unregisterPairingExchange(exchangeID: UUID, token: ExchangeAdmissionToken? = nil) {
        pairingCloseHandlers.removeValue(forKey: exchangeID)
        pairingWaitTokens.removeValue(forKey: exchangeID)
        _ = admissionCore.removeOpenExchange(exchangeID: exchangeID, token: token)
    }

    func pairingAdmit(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        source: String,
        frame: WireFrame
    ) -> ServerStepAction {
        guard isExchangeAuthorized(exchangeID: exchangeID, token: token) else {
            cleanupUnauthorizedPairingExchange(exchangeID: exchangeID, token: token)
            return .close
        }
        let actions = pairingResponder.admitConnection(
            exchangeID: exchangeID,
            source: source,
            frame: frame,
            nowMs: clock.nowMs()
        )
        return processPairingActions(actions, currentExchangeID: exchangeID)
    }

    func pairingReceiveFrame(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        waitToken: UInt64,
        frame: WireFrame
    ) -> ServerStepAction {
        guard isExchangeAuthorized(exchangeID: exchangeID, token: token) else {
            cleanupUnauthorizedPairingExchange(exchangeID: exchangeID, token: token)
            return .close
        }
        let actions = pairingResponder.receiveFrame(
            exchangeID: exchangeID,
            waitToken: waitToken,
            frame: frame,
            nowMs: clock.nowMs(),
            wallNow: wallClock()
        )
        return processPairingActions(actions, currentExchangeID: exchangeID)
    }

    func pairingTimeout(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        waitToken: UInt64,
        deadlineMs: UInt64
    ) {
        defer {
            pairingCloseHandlers.removeValue(forKey: exchangeID)
            pairingWaitTokens.removeValue(forKey: exchangeID)
            _ = admissionCore.removeOpenExchange(exchangeID: exchangeID, token: token)
        }
        guard isExchangeAuthorized(exchangeID: exchangeID, token: token) else {
            return
        }
        let actions = pairingResponder.handleWaitTimeout(
            exchangeID: exchangeID,
            waitToken: waitToken,
            nowMs: max(clock.nowMs(), deadlineMs)
        )
        _ = processPairingActions(actions, currentExchangeID: exchangeID)
    }

    func pairingAbort(exchangeID: UUID, token: ExchangeAdmissionToken?, waitToken: UInt64?) {
        defer {
            pairingCloseHandlers.removeValue(forKey: exchangeID)
            pairingWaitTokens.removeValue(forKey: exchangeID)
            _ = admissionCore.removeOpenExchange(exchangeID: exchangeID, token: token)
        }
        let effectiveWait = waitToken ?? pairingWaitTokens[exchangeID]
        guard let effectiveWait else { return }
        let actions = pairingResponder.abort(
            exchangeID: exchangeID,
            waitToken: effectiveWait,
            nowMs: clock.nowMs()
        )
        _ = processPairingActions(actions, currentExchangeID: exchangeID)
    }

    private func closeRegisteredPairingExchange(_ exchangeID: UUID) {
        pairingWaitTokens.removeValue(forKey: exchangeID)
        _ = admissionCore.removeOpenExchange(exchangeID: exchangeID)
        if let close = pairingCloseHandlers.removeValue(forKey: exchangeID) {
            close()
        }
    }

    private func processPairingActions(
        _ actions: [PairingResponderAction],
        currentExchangeID: UUID?
    ) -> ServerStepAction {
        var resultAction: ServerStepAction = .close
        var keepRegistered = false

        for action in actions {
            switch action {
            case .sendFrame(let exID, let frameBytes, let wait):
                if exID == currentExchangeID, let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) {
                    resultAction = .sendAndContinue(frame, wait: wait)
                    pairingWaitTokens[exID] = wait.token
                    keepRegistered = true
                }

            case .sendRejectAndClose(let exID, let reason, let frameBytes):
                if reason == .storage {
                    callbacks.onStorageFailed?("Pairing storage failed")
                }
                if exID == currentExchangeID, let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) {
                    resultAction = .sendAndClose(frame)
                } else {
                    closeRegisteredPairingExchange(exID)
                }

            case .closeExchange(let exID, let failure):
                if failure == .storageFailed {
                    callbacks.onStorageFailed?("Pairing storage failed")
                }
                if exID == currentExchangeID {
                    if case .sendAndClose = resultAction {
                        // Preserve any explicit PairReject already queued.
                    } else {
                        resultAction = .close
                    }
                } else {
                    closeRegisteredPairingExchange(exID)
                }

            case .ignoreSource(let exID):
                if exID == currentExchangeID {
                    resultAction = .close
                } else {
                    closeRegisteredPairingExchange(exID)
                }

            case .codeExpired(let codeToken):
                codeExpiryTask?.cancel()
                codeExpiryTask = nil
                callbacks.onCodeExpired?(codeToken)

            case .codeVoided(let codeToken):
                codeExpiryTask?.cancel()
                codeExpiryTask = nil
                callbacks.onCodeVoided?(codeToken)

            case .stagedPending(let codeToken, let revision, let expires):
                codeExpiryTask?.cancel()
                codeExpiryTask = nil
                armPendingExpiryTimer(revision: revision, expires: expires)
                callbacks.onStagedPending?(codeToken, revision, expires)

            case .promoted(let revision, let invalidatedRevisions):
                cancelPendingExpiryTimer()
                invalidateRevisionsImmediately(Set(invalidatedRevisions))
                needsAuthoritativeBootstrapSync = false
                lastKnownActiveRevision = revision
                credentialSyncSequence &+= 1
                callbacks.onPromoted?(revision, invalidatedRevisions)
                callbacks.onCredentialChanged?(revision, invalidatedRevisions)
            }
        }

        if let currentExchangeID, !keepRegistered {
            pairingCloseHandlers.removeValue(forKey: currentExchangeID)
            pairingWaitTokens.removeValue(forKey: currentExchangeID)
            _ = admissionCore.removeOpenExchange(exchangeID: currentExchangeID)
        }
        return resultAction
    }

    private func armCodeExpiryTimer(codeToken: UInt64, expiresAtMs: UInt64) {
        codeExpiryTask?.cancel()
        let remainingMs = clock.remainingMs(until: expiresAtMs) ?? 0
        codeExpiryTask = Task { [weak self] in
            if remainingMs > 0 {
                try? await Task.sleep(for: .milliseconds(Int64(clamping: remainingMs)))
            }
            guard !Task.isCancelled, let self else { return }
            await self.handlePairingCodeExpiry(codeToken: codeToken)
        }
    }

    private func startRestoredPendingExpiryTimerIfNeeded() {
        guard pendingExpiryTask == nil else { return }
        if needsPendingRestoreFromStore || needsAuthoritativeBootstrapSync {
            armPendingRestoreRetryTimer()
        } else if let tracked = pendingExpiry {
            armPendingExpiryTimer(revision: tracked.revision, expires: tracked.expires)
        }
    }

    private func armPendingExpiryTimer(revision: UUID, expires: Date, minimumDelayMs: UInt64 = 0) {
        pendingExpiryTask?.cancel()
        pendingExpiry = TrackedPendingExpiry(revision: revision, expires: expires)
        needsPendingRestoreFromStore = false
        let delaySeconds = max(0, expires.timeIntervalSince(wallClock()))
        let computedMs = UInt64(clamping: Int64((delaySeconds * 1_000.0).rounded(.up)))
        let delayMs = max(minimumDelayMs, computedMs)
        pendingExpiryTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(Int64(clamping: delayMs)))
            }
            guard !Task.isCancelled, let self else { return }
            await self.expirePendingIfMatches(revision: revision)
        }
    }

    private func armPendingRestoreRetryTimer() {
        pendingExpiryTask?.cancel()
        let retryMs = pendingExpiryRetryDelayMs
        pendingExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int64(clamping: retryMs)))
            guard !Task.isCancelled, let self else { return }
            await self.restorePendingFromStoreIfNeeded()
        }
    }

    private func reconcileTrackedPendingExpiry(
        loadedPending: PeerRecord?,
        loadedExpiry: Date?,
        rearmExistingIfRunning: Bool
    ) -> UUID? {
        let previousPending = pendingExpiry
        if let pending = loadedPending, let expiry = loadedExpiry {
            let expiredPrevious = (previousPending != nil && previousPending?.revision != pending.revision)
                ? previousPending?.revision
                : nil
            if rearmExistingIfRunning || previousPending?.revision != pending.revision || pendingExpiryTask == nil {
                armPendingExpiryTimer(revision: pending.revision, expires: expiry)
            }
            return expiredPrevious
        }
        if let previousPending {
            cancelPendingExpiryTimer()
            return previousPending.revision
        }
        return nil
    }

    private func restorePendingFromStoreIfNeeded() {
        guard needsPendingRestoreFromStore || needsAuthoritativeBootstrapSync else { return }
        let priorTask = pendingExpiryTask
        pendingExpiryTask = nil
        priorTask?.cancel()
        do {
            let loaded = try store.load()
            let neededBootstrapSync = needsAuthoritativeBootstrapSync
            needsPendingRestoreFromStore = false
            needsAuthoritativeBootstrapSync = false
            let activeRevision = loaded.active.first?.revision
            lastKnownActiveRevision = activeRevision
            let expiredPendingRevision = reconcileTrackedPendingExpiry(
                loadedPending: loaded.pending,
                loadedExpiry: loaded.expiry,
                rearmExistingIfRunning: true
            )
            if neededBootstrapSync {
                credentialSyncSequence &+= 1
                callbacks.onCredentialChanged?(activeRevision, [])
            }
            if let expiredPendingRevision {
                callbacks.onPendingExpired?(expiredPendingRevision)
            }
        } catch {
            callbacks.onStorageFailed?("Pending credential restore failed: \(error)")
            armPendingRestoreRetryTimer()
        }
    }

    private func cancelPendingExpiryTimer() {
        pendingExpiryTask?.cancel()
        pendingExpiryTask = nil
        pendingExpiry = nil
        needsPendingRestoreFromStore = false
    }

    private func expirePendingIfMatches(revision: UUID) {
        guard let tracked = pendingExpiry, tracked.revision == revision else { return }
        pendingExpiryTask = nil

        // If the wall clock moved backwards or the timer woke early, keep tracking and reschedule
        // for the remaining interval instead of losing the pending revision.
        let now = wallClock()
        if now < tracked.expires {
            let remainingSeconds = tracked.expires.timeIntervalSince(now)
            let remainingMs = max(1, UInt64(clamping: Int64((remainingSeconds * 1_000.0).rounded(.up))))
            armPendingExpiryTimer(revision: tracked.revision, expires: tracked.expires, minimumDelayMs: remainingMs)
            return
        }

        // Retain `pendingExpiry` until removal from the store is positively confirmed!
        do {
            // `store.load()` purges expired pending alone while preserving active credentials.
            let loaded = try store.load()
            if let stillPending = loaded.pending, stillPending.revision == revision {
                let nextExpiry = loaded.expiry ?? tracked.expires
                let remainingSeconds = max(0, nextExpiry.timeIntervalSince(wallClock()))
                let remainingMs = UInt64(clamping: Int64((remainingSeconds * 1_000.0).rounded(.up)))
                armPendingExpiryTimer(
                    revision: revision,
                    expires: nextExpiry,
                    minimumDelayMs: max(remainingMs, pendingExpiryRetryDelayMs)
                )
                return
            }
            pendingExpiry = nil
            if let replacement = loaded.pending, let replacementExpiry = loaded.expiry {
                armPendingExpiryTimer(revision: replacement.revision, expires: replacementExpiry)
            }
            callbacks.onPendingExpired?(revision)
        } catch {
            callbacks.onStorageFailed?("Pending credential expiry cleanup failed: \(error)")
            armPendingExpiryTimer(
                revision: tracked.revision,
                expires: tracked.expires,
                minimumDelayMs: pendingExpiryRetryDelayMs
            )
        }
    }

    private func checkPendingExpiryIfNeeded() {
        if needsPendingRestoreFromStore || needsAuthoritativeBootstrapSync {
            restorePendingFromStoreIfNeeded()
            return
        }
        guard let tracked = pendingExpiry else { return }
        if wallClock() < tracked.expires {
            if pendingExpiryTask == nil {
                armPendingExpiryTimer(revision: tracked.revision, expires: tracked.expires)
            }
            return
        }
        expirePendingIfMatches(revision: tracked.revision)
    }

    // MARK: - Serialized SessionResponder Operations

    private func createSessionResponder(exchangeID: UUID) {
        var responder = SessionResponder(
            localID: localID,
            store: store,
            challenges: challenges,
            random: random
        )
        _ = responder.begin(nowMs: clock.nowMs())
        sessionResponders[exchangeID] = responder
    }

    public func sessionHello(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        frame: WireFrame
    ) -> ServerStepAction {
        sessionReceiveHello(exchangeID: exchangeID, token: token, frame: frame)
    }

    func sessionReceiveHello(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        frame: WireFrame
    ) -> ServerStepAction {
        guard isExchangeAuthorized(exchangeID: exchangeID, token: token) else {
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            return .close
        }
        if sessionResponders[exchangeID] == nil {
            createSessionResponder(exchangeID: exchangeID)
        }
        guard var responder = sessionResponders[exchangeID] else {
            return .close
        }
        let wallNow = wallClock()
        var candidateSnapshotRevisions: Set<UUID> = []
        if let hello = try? HelloMessage.decode(frame), let loaded = try? store.load() {
            for rec in loaded.active where rec.id == hello.idI {
                candidateSnapshotRevisions.insert(rec.revision)
            }
            if let pending = loaded.pending,
               pending.id == hello.idI,
               let expiry = loaded.expiry,
               wallNow < expiry
            {
                candidateSnapshotRevisions.insert(pending.revision)
            }
        }
        observedStore.resetObservedError()
        let result = responder.receiveHello(frame, nowMs: clock.nowMs(), wallNow: wallNow)
        let helloStorageError = observedStore.takeObservedError()
        switch result {
        case .sendChallenge(let frameBytes, let wait):
            sessionResponders[exchangeID] = responder
            if !candidateSnapshotRevisions.isEmpty {
                sessionSnapshottedRevisions[exchangeID] = candidateSnapshotRevisions
            }
            guard let outbound = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
                return .close
            }
            return .sendAndContinue(outbound, wait: wait)
        case .rejectPlain(let reason, let frameBytes):
            if reason == .version {
                callbacks.onVersionMismatch?()
            }
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            guard let outbound = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                return .close
            }
            return .sendAndClose(outbound)
        case .close:
            if let helloStorageError {
                callbacks.onStorageFailed?("Session Hello \(helloStorageError.operation) failed: \(helloStorageError.message)")
            }
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            return .close
        }
    }

    /// Accept Offer transaction: atomically verifies exchange authorization and socket liveness,
    /// authenticates `Offer`, promotes pending credential (immediately invalidating prior-revision
    /// tickets, queued writes, and exchanges and delivering `onPromoted` + `onCredentialChanged`),
    /// binds the disconnect watch, registers the held Offer ticket, and synchronously delivers
    /// `onOffer` in ONE serialized step before returning.
    public func acceptOffer(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        frame: WireFrame,
        waitToken: UInt64?,
        connection: any SignalingConnection,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        watchState: SignalingOfferWatchState,
        newID: @Sendable () -> UUID = { UUID() }
    ) -> AcceptOfferOutcome {
        guard isExchangeAuthorized(exchangeID: exchangeID, token: token),
              watchState.disconnectReason == nil,
              !connection.isClosedSnapshot,
              connection.checkLiveBeforeTicketTransfer() == nil
        else {
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            return .close
        }
        guard var responder = sessionResponders[exchangeID] else {
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            return .close
        }
        if let activeWait = responder.activeWait, waitToken != activeWait.token {
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            return .close
        }

        observedStore.resetObservedError()
        let result = responder.receiveOffer(frame, nowMs: clock.nowMs(), wallNow: wallClock())
        let offerStorageError = observedStore.takeObservedError()
        switch result {
        case .admitted(let admission):
            // Process pending promotion and immediately invalidate all replaced-revision tickets,
            // writes, and exchanges BEFORE registering the new Offer ticket and delivering onOffer.
            if admission.promotedFromPending {
                cancelPendingExpiryTimer()
                invalidateRevisionsImmediately(
                    Set(admission.invalidatedRevisions),
                    excludingExchangeID: exchangeID
                )
                needsAuthoritativeBootstrapSync = false
                lastKnownActiveRevision = admission.revision
                credentialSyncSequence &+= 1
                callbacks.onPromoted?(admission.revision, admission.invalidatedRevisions)
                callbacks.onCredentialChanged?(admission.revision, admission.invalidatedRevisions)
            } else if needsAuthoritativeBootstrapSync || lastKnownActiveRevision != admission.revision {
                // If an initial launch Keychain read failed before Keychain recovered,
                // synchronously publish the verified authoritative active revision to the receiver
                // BEFORE delivering the Offer so ReceiverMachine does not reject it as unrecognised.
                needsAuthoritativeBootstrapSync = false
                needsPendingRestoreFromStore = false
                lastKnownActiveRevision = admission.revision
                credentialSyncSequence &+= 1
                callbacks.onCredentialChanged?(admission.revision, [])
            }

            let linkID = newID()
            let ticket = newID()
            if connection.checkLiveBeforeTicketTransfer() != nil
                || watchState.bindTicketIfLive(ticket) != nil
                || connection.isClosedSnapshot
            {
                responder.close()
                cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
                return .close
            }

            sessionResponders[exchangeID] = responder
            sessionMatchedRevisions[exchangeID] = admission.revision
            sessionSnapshottedRevisions.removeValue(forKey: exchangeID)
            admissionCore.registerOfferTicket(
                AdmissionAuthorityCore.HeldOfferTicket(
                    linkID: linkID,
                    ticket: ticket,
                    session: admission.session,
                    revision: admission.revision,
                    exchangeID: exchangeID,
                    token: token,
                    boundary: boundary,
                    expectedTarget: expectedTarget,
                    listenerGeneration: listenerGeneration,
                    connection: connection,
                    watchState: watchState,
                    fallbackExchange: nil
                )
            )
            // Deliver Offer synchronously inside the same serialized step that registers the ticket,
            // strictly before any subsequent cancellation can execute on this executor.
            deliverOffer(
                linkID: linkID,
                ticket: ticket,
                peer: admission.peer,
                revision: admission.revision,
                session: admission.session,
                boundary: boundary,
                sdp: admission.sdp
            )
            return .offerDispatched(
                linkID: linkID,
                ticket: ticket,
                offer: VerifiedOffer(
                    peer: admission.peer,
                    revision: admission.revision,
                    session: admission.session,
                    sdp: admission.sdp,
                    promotedFromPending: admission.promotedFromPending,
                    invalidatedRevisions: admission.invalidatedRevisions
                )
            )

        case .rejectPlain(let reason, let frameBytes):
            if reason == .version {
                callbacks.onVersionMismatch?()
            }
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            guard let outbound = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                return .close
            }
            return .sendAndClose(outbound)

        case .close:
            if let offerStorageError {
                callbacks.onStorageFailed?("Session Offer \(offerStorageError.operation) failed: \(offerStorageError.message)")
            }
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            return .close
        }
    }

    /// Commit Answer transaction: atomically validates ticket, link, session, tailnet membership,
    /// boundary, and active `PairingStore` revision, runs the Receiver's mandatory synchronous
    /// `commit` closure, and synchronously enqueues the signed Answer (or refusal) wire frame onto
    /// `connection` — ALL in ONE non-suspending step.
    public func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        frameWaitTimeoutMs: UInt64 = Timing.frameWaitTimeoutMs,
        commit: @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) -> ReplyCommitOutcome {
        guard let validated = takeAndValidateHeldTicket(linkID: linkID, ticket: ticket, session: session) else {
            return rejectedTicketLookupOutcome(linkID: linkID, ticket: ticket, session: session)
        }
        switch validated {
        case .rejected(let outcome):
            return outcome
        case .ready(let held, var responder):
            // 1. Validate active credential revision in PairingStore + SDP + sign Answer FIRST via Core!
            var candidateResponder = responder
            observedStore.resetObservedError()
            let commitResult = candidateResponder.commitAnswer(sdp: sdp)
            let commitStorageError = observedStore.takeObservedError()
            switch commitResult {
            case .sendAnswer(let frameBytes):
                guard let answerFrame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                    responder.close()
                    return .rejectedWithoutWrite(
                        linkID: held.linkID,
                        connectionID: held.exchangeID,
                        connection: held.connection,
                        failure: .malformed,
                        notifyReplied: true
                    )
                }

                // 2. Active revision, membership, boundary, link, ticket, and session are all verified.
                //    Run Receiver's mandatory synchronous commit closure INSIDE this exact same serialized step!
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
                    // 3. Synchronously enqueue the signed Answer onto the connection BEFORE releasing the executor!
                    return enqueueFinalReplyLocked(
                        held: held,
                        frame: answerFrame,
                        commitFailure: nil,
                        frameWaitTimeoutMs: frameWaitTimeoutMs
                    )

                case .refuse(let refusalReply, let failure):
                    let refusalEncoded = encodeNonAnswerReply(responder: &responder, reply: refusalReply)
                    return enqueueFinalReplyLocked(
                        held: held,
                        frame: refusalEncoded.frame,
                        commitFailure: failure,
                        frameWaitTimeoutMs: frameWaitTimeoutMs
                    )
                }

            case .rejectPlain(let reason, let frameBytes):
                // Active revision became stale/revoked: Receiver commit closure is NEVER called!
                let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes)
                return enqueueFinalReplyLocked(
                    held: held,
                    frame: frame,
                    commitFailure: reason.signalFailure,
                    frameWaitTimeoutMs: frameWaitTimeoutMs
                )

            case .sendReject(let reason, let frameBytes):
                let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes)
                return enqueueFinalReplyLocked(
                    held: held,
                    frame: frame,
                    commitFailure: reason.signalFailure,
                    frameWaitTimeoutMs: frameWaitTimeoutMs
                )

            case .close(let failure):
                if let commitStorageError {
                    callbacks.onStorageFailed?("Session Answer commit \(commitStorageError.operation) failed: \(commitStorageError.message)")
                }
                return .rejectedWithoutWrite(
                    linkID: held.linkID,
                    connectionID: held.exchangeID,
                    connection: held.connection,
                    failure: failure,
                    notifyReplied: true
                )
            }
        }
    }

    /// Reject transaction: sends a strictly non-Answer reply (`.busy`, `.noCandidate`, `.internalError`,
    /// `.notRecognised`, `.close`) for a held Offer ticket in ONE non-suspending serialized step on
    /// the credential executor.
    public func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply,
        frameWaitTimeoutMs: UInt64 = Timing.frameWaitTimeoutMs
    ) -> ReplyCommitOutcome {
        guard let validated = takeAndValidateHeldTicket(linkID: linkID, ticket: ticket, session: session) else {
            return rejectedTicketLookupOutcome(linkID: linkID, ticket: ticket, session: session)
        }
        switch validated {
        case .rejected(let outcome):
            return outcome
        case .ready(let held, var responder):
            let encoded = encodeNonAnswerReply(responder: &responder, reply: reply)
            return enqueueFinalReplyLocked(
                held: held,
                frame: encoded.frame,
                commitFailure: encoded.commitFailure,
                frameWaitTimeoutMs: frameWaitTimeoutMs
            )
        }
    }

    private enum HeldTicketValidation {
        case ready(AdmissionAuthorityCore.HeldOfferTicket, SessionResponder)
        case rejected(AuthorityReplyCommitOutcome)
    }

    private func rejectedTicketLookupOutcome(
        linkID: UUID,
        ticket: UUID,
        session: UUID
    ) -> AuthorityReplyCommitOutcome {
        guard let peeked = admissionCore.peekOfferTicket(ticket) else {
            let failure = admissionCore.invalidatedFailure(for: ticket) ?? .cancelled
            return .rejectedWithoutWrite(
                linkID: nil,
                connectionID: nil,
                connection: nil,
                failure: failure,
                notifyReplied: false
            )
        }
        if peeked.linkID != linkID || peeked.session != session {
            return .rejectedWithoutWrite(
                linkID: nil,
                connectionID: nil,
                connection: nil,
                failure: .malformed,
                notifyReplied: false
            )
        }
        return .rejectedWithoutWrite(
            linkID: nil,
            connectionID: nil,
            connection: nil,
            failure: .cancelled,
            notifyReplied: false
        )
    }

    private func takeAndValidateHeldTicket(
        linkID: UUID,
        ticket: UUID,
        session: UUID
    ) -> HeldTicketValidation? {
        guard let peeked = admissionCore.peekOfferTicket(ticket),
              peeked.linkID == linkID,
              peeked.session == session,
              let held = admissionCore.removeOfferTicket(ticket)
        else {
            return nil
        }

        let finalSocketFailure = held.connection.checkLiveBeforeTicketTransfer()
        held.connection.stopDisconnectWatch()

        // Verify tailnet membership, bound target, listener generation, and admission token.
        let authorized: Bool
        if let token = held.token {
            authorized = admissionCore.authorizeExchange(exchangeID: held.exchangeID, token: token) != nil
        } else {
            authorized = admissionCore.isPeerCurrentlyAllowed(
                remoteIP: held.boundary.remoteAddress,
                expectedTarget: held.expectedTarget,
                listenerGeneration: held.listenerGeneration
            )
        }
        _ = admissionCore.removeOpenExchange(exchangeID: held.exchangeID, token: held.token)

        guard authorized else {
            if var r = sessionResponders.removeValue(forKey: held.exchangeID) { r.close() }
            sessionMatchedRevisions.removeValue(forKey: held.exchangeID)
            admissionCore.recordInvalidatedTicket(ticket, failure: .boundaryViolation)
            return .rejected(
                .rejectedWithoutWrite(
                    linkID: held.linkID,
                    connectionID: held.exchangeID,
                    connection: held.connection,
                    failure: .boundaryViolation,
                    notifyReplied: true
                )
            )
        }

        guard held.watchState.disconnectReason == nil,
              finalSocketFailure == nil,
              !held.connection.isClosedSnapshot
        else {
            let reason = held.watchState.disconnectReason ?? finalSocketFailure ?? .cancelled
            if var r = sessionResponders.removeValue(forKey: held.exchangeID) { r.close() }
            sessionMatchedRevisions.removeValue(forKey: held.exchangeID)
            admissionCore.recordInvalidatedTicket(ticket, failure: reason)
            return .rejected(
                .rejectedWithoutWrite(
                    linkID: held.linkID,
                    connectionID: held.exchangeID,
                    connection: held.connection,
                    failure: reason,
                    notifyReplied: true
                )
            )
        }

        guard var responder = sessionResponders.removeValue(forKey: held.exchangeID) else {
            sessionMatchedRevisions.removeValue(forKey: held.exchangeID)
            return .rejected(
                .rejectedWithoutWrite(
                    linkID: held.linkID,
                    connectionID: held.exchangeID,
                    connection: held.connection,
                    failure: .cancelled,
                    notifyReplied: true
                )
            )
        }
        let matchedRevision = sessionMatchedRevisions.removeValue(forKey: held.exchangeID)
        guard matchedRevision == held.revision else {
            responder.close()
            return .rejected(
                .rejectedWithoutWrite(
                    linkID: held.linkID,
                    connectionID: held.exchangeID,
                    connection: held.connection,
                    failure: .notRecognised,
                    notifyReplied: true
                )
            )
        }

        return .ready(held, responder)
    }

    private func enqueueFinalReplyLocked(
        held: AdmissionAuthorityCore.HeldOfferTicket,
        frame: WireFrame?,
        commitFailure: SignalFailure?,
        frameWaitTimeoutMs: UInt64
    ) -> AuthorityReplyCommitOutcome {
        let releaseHook = admissionCore.listenerHooks?.onConnectionReleased
        let repliedHook = admissionCore.listenerHooks?.onReplied
        let conn = held.connection
        let connID = held.exchangeID
        let linkID = held.linkID
        let ticket = held.ticket

        guard let frame else {
            conn.close()
            releaseHook?(connID)
            let finalResult: Result<Void, SignalFailure> = commitFailure.map { .failure($0) } ?? .success(())
            repliedHook?(linkID, ticket, finalResult)
            return .enqueued(
                linkID: linkID,
                connectionID: connID,
                connection: conn,
                writeWaiter: nil,
                commitFailure: commitFailure
            )
        }
        let waiter = EnqueuedWriteWaiter()
        let completionState = OSAllocatedUnfairLock(initialState: (done: false, returnedFromEnqueue: false))
        admissionCore.registerInFlightWrite(
            AdmissionAuthorityCore.InFlightWriteEntry(
                connectionID: connID,
                remoteAddress: held.boundary.remoteAddress,
                revision: held.revision,
                listenerGeneration: held.listenerGeneration,
                connection: conn
            )
        )
        conn.enqueueWriteFrame(
            frame,
            isFinal: true,
            timeoutMs: frameWaitTimeoutMs
        ) { [weak self] writeResult in
            let (shouldComplete, isAsync): (Bool, Bool) = completionState.withLock { s in
                guard !s.done else { return (false, false) }
                s.done = true
                return (true, s.returnedFromEnqueue)
            }
            guard shouldComplete else { return }
            conn.close()
            releaseHook?(connID)
            let finalResult: Result<Void, SignalFailure> = commitFailure.map { .failure($0) } ?? writeResult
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
            _ = admissionCore.finishInFlightWrite(connectionID: connID)
        }
        return .enqueued(
            linkID: linkID,
            connectionID: connID,
            connection: conn,
            writeWaiter: waiter,
            commitFailure: commitFailure
        )
    }

    private func encodeNonAnswerReply(responder: inout SessionResponder, reply: NonAnswerReply) -> EncodedServerReply {
        observedStore.resetObservedError()
        let encoded: EncodedServerReply
        switch reply {
        case .busy:
            encoded = mapSignedRejectCommit(responder.commitReject(reason: .busy))
        case .noCandidate:
            encoded = mapSignedRejectCommit(responder.commitReject(reason: .noCandidate))
        case .internalError:
            encoded = mapSignedRejectCommit(responder.commitReject(reason: .internalError))
        case .notRecognised:
            encoded = mapCommitResult(responder.commitPlainReject(reason: .notRecognised), forcedFailure: nil)
        case .close:
            responder.close()
            encoded = EncodedServerReply(frame: nil, commitFailure: nil)
        }
        if encoded.frame == nil, let storageErr = observedStore.takeObservedError() {
            callbacks.onStorageFailed?("Session Reject \(storageErr.operation) failed: \(storageErr.message)")
        } else {
            observedStore.resetObservedError()
        }
        return encoded
    }

    private func finishInFlightWrite(connectionID: UUID) {
        _ = admissionCore.finishInFlightWrite(connectionID: connectionID)
    }

    func cancelTicket(_ ticket: UUID) async -> (connectionID: UUID, connection: any SignalingConnection)? {
        guard let held = admissionCore.removeOfferTicket(ticket, recordFailure: .cancelled) else {
            return nil
        }
        held.connection.stopDisconnectWatch()
        cleanupUnauthorizedSessionExchange(exchangeID: held.exchangeID, token: held.token)
        return (held.exchangeID, held.connection)
    }

    func handleTicketDisconnect(
        ticket: UUID,
        reason: SignalFailure
    ) async {
        guard let held = admissionCore.removeOfferTicket(ticket, recordFailure: reason) else {
            return
        }
        held.connection.stopDisconnectWatch()
        cleanupUnauthorizedSessionExchange(exchangeID: held.exchangeID, token: held.token)
        held.connection.close()
        admissionCore.listenerHooks?.onConnectionReleased(held.exchangeID)
        deliverTicketCancelled(linkID: held.linkID, ticket: held.ticket)
    }

    /// Scoped connection closure transaction: revokes any open pairing or session exchange for
    /// `connectionID`, aborts its responder with the registered wait token, removes all handlers,
    /// cancels any held Offer ticket (synchronously delivering `onTicketCancelled`), closes any
    /// in-flight reply write, closes the connection, and releases its quota slot before returning.
    public func closeConnection(_ connectionID: UUID) {
        let hooks = admissionCore.listenerHooks

        // 1. Revoke the open exchange admission token first so no queued PairConfirmI, PairDone,
        //    Hello, or Offer frame can pass authorization after scoped closure.
        let removedExchange = admissionCore.removeOpenExchange(exchangeID: connectionID)

        // 2. Abort & unregister any pairing exchange state using the registered wait token.
        let pairingCloseHandler = pairingCloseHandlers.removeValue(forKey: connectionID)
        let pairingWaitToken = pairingWaitTokens.removeValue(forKey: connectionID)
        if let pairingWaitToken {
            let actions = pairingResponder.abort(
                exchangeID: connectionID,
                waitToken: pairingWaitToken,
                nowMs: clock.nowMs()
            )
            _ = processPairingActions(actions, currentExchangeID: nil)
        }

        // 3. Close & unregister any session responder state.
        if var responder = sessionResponders.removeValue(forKey: connectionID) {
            responder.close()
        }
        sessionMatchedRevisions.removeValue(forKey: connectionID)
        sessionSnapshottedRevisions.removeValue(forKey: connectionID)

        // 4. Cancel any held Offer ticket for this connection and deliver onTicketCancelled synchronously.
        if let held = admissionCore.removeOfferTicket(forConnectionID: connectionID, recordFailure: .cancelled) {
            held.connection.stopDisconnectWatch()
            held.connection.close()
            hooks?.onConnectionReleased(held.exchangeID)
            deliverTicketCancelled(linkID: held.linkID, ticket: held.ticket)
        }

        // 5. Close any in-flight reply write for this connection.
        if let write = admissionCore.finishInFlightWrite(connectionID: connectionID) {
            write.connection.close()
            hooks?.onConnectionReleased(write.connectionID)
        }

        // 6. Close the underlying connection and evict its listener slot.
        removedExchange?.closeConnection()
        if removedExchange == nil {
            pairingCloseHandler?()
        }
        hooks?.onEvictConnection(connectionID)
    }

    func sessionEncodeNonAnswerReply(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        reply: NonAnswerReply
    ) -> EncodedServerReply {
        guard isExchangeAuthorized(exchangeID: exchangeID, token: token) else {
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
            return EncodedServerReply(frame: nil, commitFailure: .boundaryViolation)
        }
        _ = admissionCore.removeOpenExchange(exchangeID: exchangeID, token: token)
        guard var responder = sessionResponders.removeValue(forKey: exchangeID) else {
            return EncodedServerReply(frame: nil, commitFailure: .cancelled)
        }
        _ = sessionMatchedRevisions.removeValue(forKey: exchangeID)
        return encodeNonAnswerReply(responder: &responder, reply: reply)
    }

    func sessionTimeout(
        exchangeID: UUID,
        token: ExchangeAdmissionToken?,
        waitToken: UInt64,
        deadlineMs: UInt64
    ) {
        guard var responder = sessionResponders[exchangeID] else { return }
        if responder.handleWaitTimeout(token: waitToken, nowMs: max(clock.nowMs(), deadlineMs)) {
            cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
        } else {
            sessionResponders[exchangeID] = responder
        }
    }

    func sessionAbort(exchangeID: UUID, token: ExchangeAdmissionToken?) {
        cleanupUnauthorizedSessionExchange(exchangeID: exchangeID, token: token)
    }

    private func mapSignedRejectCommit(_ result: SessionResponderCommitResult) -> EncodedServerReply {
        switch result {
        case .sendReject(_, let frameBytes):
            guard let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes) else {
                return EncodedServerReply(frame: nil, commitFailure: .malformed)
            }
            return EncodedServerReply(frame: frame, commitFailure: nil)
        case .rejectPlain(let reason, let frameBytes):
            let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes)
            return EncodedServerReply(frame: frame, commitFailure: reason.signalFailure)
        case .close(let failure):
            return EncodedServerReply(frame: nil, commitFailure: failure)
        case .sendAnswer:
            return EncodedServerReply(frame: nil, commitFailure: .malformed)
        }
    }

    private func mapCommitResult(
        _ result: SessionResponderCommitResult,
        forcedFailure: SignalFailure?
    ) -> EncodedServerReply {
        switch result {
        case .rejectPlain(let reason, let frameBytes):
            let frame = CoreAdapterHelpers.decodeOutboundFrame(frameBytes)
            return EncodedServerReply(frame: frame, commitFailure: forcedFailure ?? (frame == nil ? reason.signalFailure : nil))
        case .close(let failure):
            return EncodedServerReply(frame: nil, commitFailure: forcedFailure ?? failure)
        case .sendAnswer, .sendReject:
            return EncodedServerReply(frame: nil, commitFailure: forcedFailure ?? .malformed)
        }
    }
}

/// Internal per-connection server pairing exchange backed by the shared `PairingResponder` on `CoreCredentialExecutor`.
internal final class CorePairingServerExchange: ServerSignalingExchange, @unchecked Sendable {
    private let exchangeID: UUID
    private let admissionToken: ExchangeAdmissionToken?
    private let source: String
    private let executor: CoreCredentialExecutor
    private let didAdmit = LockedFlag()

    init(
        exchangeID: UUID,
        source: String,
        executor: CoreCredentialExecutor,
        admissionToken: ExchangeAdmissionToken? = nil
    ) {
        self.exchangeID = exchangeID
        self.admissionToken = admissionToken
        self.source = source
        self.executor = executor
    }

    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
        if didAdmit.testAndSet() {
            guard let waitToken else {
                await executor.unregisterPairingExchange(exchangeID: exchangeID, token: admissionToken)
                return .close
            }
            return await executor.pairStep(
                exchangeID: exchangeID,
                token: admissionToken,
                source: source,
                frame: frame,
                waitToken: waitToken
            ).asInternalFrameAction
        } else {
            return await executor.pairStep(
                exchangeID: exchangeID,
                token: admissionToken,
                source: source,
                frame: frame,
                waitToken: nil
            ).asInternalFrameAction
        }
    }

    func encodeReply(_ reply: Reply) async -> EncodedServerReply {
        EncodedServerReply(frame: nil, commitFailure: .malformed)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        await executor.pairingTimeout(
            exchangeID: exchangeID,
            token: admissionToken,
            waitToken: waitToken,
            deadlineMs: deadlineMs
        )
    }

    func abort(waitToken: UInt64?, reason: SignalFailure) async {
        await executor.pairingAbort(exchangeID: exchangeID, token: admissionToken, waitToken: waitToken)
    }
}

/// Authority-backed server codec joining `SignalingListener` with `CoreCredentialExecutor`
/// (serving both `SessionResponder` and `PairingResponder` exchanges on one serialized executor).
public struct CoreServerSignalingCodec: Sendable {
    public let executor: CoreCredentialExecutor

    public init(executor: CoreCredentialExecutor) {
        self.executor = executor
    }
}

extension CoreServerSignalingCodec: AdmissionAuthorityBackedCodec {
    internal var admissionAuthority: any SignalingAdmissionAuthority { executor }

    internal func makeExchange(
        connectionID: UUID,
        boundary: LinkBoundary,
        firstFrameType: UInt8,
        closeConnection: @escaping @Sendable () -> Void
    ) async -> (any ServerSignalingExchange)? {
        if firstFrameType == FrameType.hello.rawValue {
            let opened = await executor.openExchange(
                exchangeID: connectionID,
                kind: .session,
                boundary: boundary,
                closeConnection: closeConnection
            )
            guard opened.admitted else { return nil }
            return CoreSessionServerExchange(
                exchangeID: connectionID,
                executor: executor,
                admissionToken: opened.token
            )
        } else if firstFrameType == FrameType.pairInit.rawValue {
            let opened = await executor.openExchange(
                exchangeID: connectionID,
                kind: .pairing,
                boundary: boundary,
                closeConnection: closeConnection
            )
            guard opened.admitted else { return nil }
            return CorePairingServerExchange(
                exchangeID: connectionID,
                source: boundary.remoteAddress,
                executor: executor,
                admissionToken: opened.token
            )
        }
        return nil
    }
}

/// Internal per-connection server session exchange backed by `SessionResponder` on `CoreCredentialExecutor`.
/// Only handles `Hello` through `handleFrame`; every Offer MUST go through `acceptOfferOnAuthority` -> `acceptOffer`.
internal final class CoreSessionServerExchange: ServerSignalingExchange, AuthorityOfferAcceptingExchange, @unchecked Sendable {
    private let exchangeID: UUID
    private let admissionToken: ExchangeAdmissionToken?
    private let executor: CoreCredentialExecutor
    private let receivedHello = LockedFlag()

    init(
        exchangeID: UUID,
        executor: CoreCredentialExecutor,
        admissionToken: ExchangeAdmissionToken? = nil
    ) {
        self.exchangeID = exchangeID
        self.admissionToken = admissionToken
        self.executor = executor
    }

    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
        if receivedHello.testAndSet() {
            // Offers MUST NEVER bypass `acceptOffer` (socket-watch + ticket + admission transaction).
            await executor.sessionAbort(exchangeID: exchangeID, token: admissionToken)
            return .close
        } else {
            return await executor.sessionReceiveHello(
                exchangeID: exchangeID,
                token: admissionToken,
                frame: frame
            ).asInternalFrameAction
        }
    }

    internal func acceptOfferOnAuthority(
        frame: WireFrame,
        waitToken: UInt64?,
        connection: any SignalingConnection,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        watchState: OfferWatchStateBox,
        newID: @escaping @Sendable () -> UUID
    ) async -> AuthorityOfferAction {
        _ = receivedHello.testAndSet()
        return await executor.acceptOffer(
            exchangeID: exchangeID,
            token: admissionToken,
            frame: frame,
            waitToken: waitToken,
            connection: connection,
            boundary: boundary,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration,
            watchState: watchState,
            newID: newID
        )
    }

    func encodeReply(_ reply: Reply) async -> EncodedServerReply {
        // Answers MUST go through `commitAnswer(..., commit:)` with an explicit Receiver commit closure.
        guard let nonAnswer = NonAnswerReply(reply) else {
            return EncodedServerReply(frame: nil, commitFailure: .malformed)
        }
        return await executor.sessionEncodeNonAnswerReply(exchangeID: exchangeID, token: admissionToken, reply: nonAnswer)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        await executor.sessionTimeout(
            exchangeID: exchangeID,
            token: admissionToken,
            waitToken: waitToken,
            deadlineMs: deadlineMs
        )
    }

    func abort(waitToken: UInt64?, reason: SignalFailure) async {
        await executor.sessionAbort(exchangeID: exchangeID, token: admissionToken)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func testAndSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let prev = flag
        flag = true
        return prev
    }
}
