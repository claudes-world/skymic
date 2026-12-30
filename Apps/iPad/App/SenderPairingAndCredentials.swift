// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import MicLinkSignaling

/// Serialized off-MainActor Keychain coordinator for the iPad app.
/// Keeps credential mutations and state-machine updates strictly serialized.
///
/// Guarantees:
/// - Every store mutation — including `PairingInitiator`'s `replaceLocal`, `remove(revision:clearPending:)`,
///   `stage`, and `promote` — runs under the SAME serial `storeQueue` lock.
/// - `coordinatedStore.replaceLocal(record)` delivers `.credential(active: record.revision)`
///   **synchronously** via `onCredentialChanged` BEFORE returning from `replaceLocal` (and strictly
///   BEFORE `PairDone` is sent on the wire), closing any prior session's gate and capture immediately.
/// - `remove(revision:)` derives the post-write active revision directly from `PairingRemovalResult`
///   and delivers `.credential(active: result.activeRevision)` synchronously BEFORE any follow-up
///   UI metadata refresh.
/// - `reconcileCommitted(expectedRevision:)` is strictly metadata-only: it NEVER re-publishes an
///   earlier attempt's `expectedRevision` after a failed reload.
/// - Metadata refresh failures are represented separately from an empty store so a failed `load()`
///   never hides a surviving credential.
final class iPadCredentialCoordinator: @unchecked Sendable {
    enum LoadResult: Sendable {
        case loaded(sequence: UInt64, peer: PeerRecord?)
        case failed(sequence: UInt64, authoritativeRevision: UUID?, message: String)
    }

    enum MetadataRefreshResult: Sendable {
        case loaded(PeerRecord?)
        case refreshFailed(String)
    }

    struct RefreshOutcome: Sendable {
        let sequence: UInt64
        let authoritativeRevision: UUID?
        let metadata: MetadataRefreshResult
    }

    enum RemoveResult: Sendable {
        case removed(sequence: UInt64, activeRevision: UUID?, metadata: MetadataRefreshResult)
        case notFound(sequence: UInt64, activeRevision: UUID?, metadata: MetadataRefreshResult)
        case failed(String)
    }

    enum ReconcileResult: Sendable {
        case reconciled(sequence: UInt64, actualActive: PeerRecord?, matchedExpected: PeerRecord?)
        case metadataRefreshFailed(sequence: UInt64, authoritativeRevision: UUID?, message: String)
    }

    /// `PairingStore` bridge routed through `iPadCredentialCoordinator`'s single serial queue so
    /// `PairingInitiator.replaceLocal` is serialized with `remove`/`load` and notifies the machine
    /// synchronously BEFORE returning (before `PairDone` is sent).
    final class CoordinatedPairingStore: PairingStore, @unchecked Sendable {
        private weak var coordinator: iPadCredentialCoordinator?

        init(coordinator: iPadCredentialCoordinator) {
            self.coordinator = coordinator
        }

        func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
            guard let coordinator else { throw PairingStoreError.storageFailure("coordinator deallocated") }
            return try coordinator.storeLoadSync()
        }

        func stage(_ record: PeerRecord, expires: Date) throws {
            guard let coordinator else { throw PairingStoreError.storageFailure("coordinator deallocated") }
            try coordinator.storeStageSync(record, expires: expires)
        }

        func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord {
            guard let coordinator else { throw PairingStoreError.storageFailure("coordinator deallocated") }
            return try coordinator.storePromoteSync(pendingRevision: pendingRevision, now: now)
        }

        func replaceLocal(_ record: PeerRecord) throws {
            guard let coordinator else { throw PairingStoreError.storageFailure("coordinator deallocated") }
            try coordinator.storeReplaceLocalSync(record)
        }

        @discardableResult
        func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult {
            guard let coordinator else { throw PairingStoreError.storageFailure("coordinator deallocated") }
            return try coordinator.storeRemoveSync(revision: revision, clearPending: clearPending)
        }
    }

    private let store: any PairingStore
    private let onCredentialChanged: @Sendable (UUID?) -> Void
    private let onStoreFailed: @Sendable (String) -> Void
    private let storeQueue = DispatchQueue(label: "do.claude.skymic.credentialcoordinator", qos: .userInitiated)
    private let storeQueueKey = DispatchSpecificKey<UInt8>()

    // Accessed strictly on `storeQueue`.
    private var isShutDown: Bool = false
    private var latestAuthoritativeRevision: UUID?
    private var hasCommittedAuthoritativeWrite: Bool = false
    private var nextSequence: UInt64 = 0

    private(set) lazy var coordinatedStore: CoordinatedPairingStore = CoordinatedPairingStore(coordinator: self)

    init(
        store: any PairingStore,
        onCredentialChanged: @escaping @Sendable (UUID?) -> Void,
        onStoreFailed: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.onCredentialChanged = onCredentialChanged
        self.onStoreFailed = onStoreFailed
        self.storeQueue.setSpecific(key: storeQueueKey, value: 1)
    }

    private func allocateSequenceLocked() -> UInt64 {
        nextSequence &+= 1
        return nextSequence
    }

    private func onStoreQueueSync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: storeQueueKey) != nil {
            return try body()
        }
        return try storeQueue.sync(execute: body)
    }

    func shutdown() async {
        await withCheckedContinuation { cont in
            storeQueue.async {
                self.isShutDown = true
                cont.resume()
            }
        }
    }

    // MARK: - Synchronous Coordinated Store Operations (used by PairingInitiator via `coordinatedStore`)

    fileprivate func storeLoadSync() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
        try onStoreQueueSync {
            guard !isShutDown else { throw PairingStoreError.storageFailure("coordinator shut down") }
            return try store.load()
        }
    }

    fileprivate func storeStageSync(_ record: PeerRecord, expires: Date) throws {
        try onStoreQueueSync {
            guard !isShutDown else { throw PairingStoreError.storageFailure("coordinator shut down") }
            try store.stage(record, expires: expires)
        }
    }

    fileprivate func storePromoteSync(pendingRevision: UUID, now: Date) throws -> PeerRecord {
        try onStoreQueueSync {
            guard !isShutDown else { throw PairingStoreError.storageFailure("coordinator shut down") }
            let promoted = try store.promote(pendingRevision: pendingRevision, now: now)
            hasCommittedAuthoritativeWrite = true
            latestAuthoritativeRevision = promoted.revision
            onCredentialChanged(promoted.revision)
            return promoted
        }
    }

    fileprivate func storeReplaceLocalSync(_ record: PeerRecord) throws {
        try onStoreQueueSync {
            guard !isShutDown else { throw PairingStoreError.storageFailure("coordinator shut down") }
            try store.replaceLocal(record)
            hasCommittedAuthoritativeWrite = true
            latestAuthoritativeRevision = record.revision
            // Deliver synchronously BEFORE returning
            // from replaceLocal (strictly before PairDone is sent), halting any live old session.
            onCredentialChanged(record.revision)
        }
    }

    fileprivate func storeRemoveSync(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult {
        try onStoreQueueSync {
            guard !isShutDown else { throw PairingStoreError.storageFailure("coordinator shut down") }
            let result = try store.remove(revision: revision, clearPending: clearPending)
            hasCommittedAuthoritativeWrite = true
            latestAuthoritativeRevision = result.activeRevision
            onCredentialChanged(result.activeRevision)
            return result
        }
    }

    // MARK: - Asynchronous Coordinator Operations (off MainActor)

    func loadInitial() async -> LoadResult {
        await withCheckedContinuation { cont in
            storeQueue.async {
                guard !self.isShutDown else {
                    cont.resume(returning: .loaded(sequence: 0, peer: nil))
                    return
                }
                let seq = self.allocateSequenceLocked()
                do {
                    let loaded = try self.store.load()
                    let active = loaded.active.first
                    self.latestAuthoritativeRevision = active?.revision
                    self.onCredentialChanged(active?.revision)
                    cont.resume(returning: .loaded(sequence: seq, peer: active))
                } catch {
                    let msg = "Could not load paired Mac from Keychain."
                    if !self.hasCommittedAuthoritativeWrite {
                        self.latestAuthoritativeRevision = nil
                        self.onCredentialChanged(nil)
                    }
                    self.onStoreFailed(msg)
                    cont.resume(
                        returning: .failed(
                            sequence: seq,
                            authoritativeRevision: self.latestAuthoritativeRevision,
                            message: msg
                        )
                    )
                }
            }
        }
    }

    /// Metadata-only reload used to recover UI peer metadata after a transient load failure without
    /// altering or rolling back the machine's authoritative revision unless a fresh store read succeeds.
    func refreshMetadata() async -> RefreshOutcome {
        await withCheckedContinuation { cont in
            storeQueue.async {
                guard !self.isShutDown else {
                    cont.resume(returning: RefreshOutcome(sequence: 0, authoritativeRevision: nil, metadata: .loaded(nil)))
                    return
                }
                let seq = self.allocateSequenceLocked()
                do {
                    let loaded = try self.store.load()
                    let active = loaded.active.first
                    self.latestAuthoritativeRevision = active?.revision
                    self.onCredentialChanged(active?.revision)
                    cont.resume(
                        returning: RefreshOutcome(
                            sequence: seq,
                            authoritativeRevision: active?.revision,
                            metadata: .loaded(active)
                        )
                    )
                } catch {
                    let msg = "Could not reload paired Mac from Keychain."
                    self.onStoreFailed(msg)
                    cont.resume(
                        returning: RefreshOutcome(
                            sequence: seq,
                            authoritativeRevision: self.latestAuthoritativeRevision,
                            metadata: .refreshFailed(msg)
                        )
                    )
                }
            }
        }
    }

    /// Atomically removes `revision`, synchronously delivers `result.activeRevision` to the machine
    /// before any metadata read, and represents follow-up metadata read failures separately from
    /// an empty store.
    func remove(revision: UUID) async -> RemoveResult {
        await withCheckedContinuation { cont in
            storeQueue.async {
                guard !self.isShutDown else {
                    cont.resume(returning: .removed(sequence: 0, activeRevision: nil, metadata: .loaded(nil)))
                    return
                }
                let removal: PairingRemovalResult
                do {
                    removal = try self.store.remove(revision: revision, clearPending: true)
                } catch {
                    let msg = "Could not remove paired Mac from Keychain."
                    self.onStoreFailed(msg)
                    cont.resume(returning: .failed(msg))
                    return
                }

                // Immediately notify machine from the authoritative return value BEFORE any follow-up load.
                let seq = self.allocateSequenceLocked()
                let activeRev = removal.activeRevision
                self.hasCommittedAuthoritativeWrite = true
                self.latestAuthoritativeRevision = activeRev
                self.onCredentialChanged(activeRev)

                let metadata: MetadataRefreshResult
                if let survivingRev = activeRev {
                    do {
                        let loaded = try self.store.load()
                        let peer = loaded.active.first { $0.revision == survivingRev }
                        metadata = .loaded(peer)
                    } catch {
                        let msg = "Could not reload paired Mac from Keychain."
                        self.onStoreFailed(msg)
                        metadata = .refreshFailed(msg)
                    }
                } else {
                    metadata = .loaded(nil)
                }

                switch removal {
                case .removed(let rev):
                    cont.resume(returning: .removed(sequence: seq, activeRevision: rev, metadata: metadata))
                case .notFound(let rev):
                    cont.resume(returning: .notFound(sequence: seq, activeRevision: rev, metadata: metadata))
                }
            }
        }
    }

    /// Strictly metadata-only reconciliation after `signalingDriver.pair(...)` finishes (even if
    /// the user cancelled or dismissed the sheet after local commit).
    /// NEVER re-publishes `expectedRevision` to the machine: the authoritative revision was already
    /// delivered synchronously inside `coordinatedStore.replaceLocal(...)` (or any newer write),
    /// so a failed reload can NEVER resurrect an obsolete revision.
    func reconcileCommitted(expectedRevision: UUID) async -> ReconcileResult {
        await withCheckedContinuation { cont in
            storeQueue.async {
                guard !self.isShutDown else {
                    cont.resume(returning: .reconciled(sequence: 0, actualActive: nil, matchedExpected: nil))
                    return
                }
                let seq = self.allocateSequenceLocked()
                do {
                    let loaded = try self.store.load()
                    let actualActive = loaded.active.first
                    let matchedExpected = loaded.active.first(where: { $0.revision == expectedRevision })
                    self.latestAuthoritativeRevision = actualActive?.revision
                    cont.resume(
                        returning: .reconciled(
                            sequence: seq,
                            actualActive: actualActive,
                            matchedExpected: matchedExpected
                        )
                    )
                } catch {
                    let msg = "Could not reload paired Mac from Keychain."
                    self.onStoreFailed(msg)
                    cont.resume(
                        returning: .metadataRefreshFailed(
                            sequence: seq,
                            authoritativeRevision: self.latestAuthoritativeRevision,
                            message: msg
                        )
                    )
                }
            }
        }
    }

    func loadPeer(device: DeviceID, revision: UUID) async throws -> PeerRecord? {
        try await withCheckedThrowingContinuation { cont in
            storeQueue.async {
                guard !self.isShutDown else {
                    cont.resume(returning: nil)
                    return
                }
                do {
                    let loaded = try self.store.load()
                    cont.resume(returning: loaded.active.first { $0.id == device && $0.revision == revision })
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}

/// Manages the iPad pairing flow UI state separately from credential reconciliation.
@MainActor
final class iPadPairingController {
    private struct PendingMetadataRecoveryAttempt {
        let generation: UInt64
        let expectedRevision: UUID
        let endpoint: PairingEndpoint
    }

    private let localID: DeviceID
    private let localName: String
    private let credentialCoordinator: iPadCredentialCoordinator
    private let signalingDriver: any SenderSignalingClientDriving
    private let onPairingModelChanged: @MainActor (PairingFlowModel) -> Void
    private let onPeerUpdated: @MainActor (PeerRecord?, Bool) -> Void
    private let onDismissRequested: @MainActor () -> Void
    private let onMetadataRecoveryChanged: (@MainActor (Bool) -> Void)?
    private let onMetadataRecovered: (@MainActor () -> Void)?
    private let metadataRetryBaseDelayMs: UInt64

    private(set) var currentPeer: PeerRecord?
    /// Committed credential revision whose PairDone delivery was not confirmed by the Mac.
    /// Kept independently of pairing sheet presentation so closing/dismissing the sheet before
    /// metadata recovery never discards the confirmation warning.
    private var unconfirmedMacConfirmationRevision: UUID?
    private var lastConfirmedConnectionRevision: UUID?
    var pendingMacConfirmation: Bool {
        guard let currentPeer, let unconfirmedRev = unconfirmedMacConfirmationRevision else {
            return false
        }
        return currentPeer.revision == unconfirmedRev
    }
    private(set) var needsMetadataRecovery: Bool = false
    private(set) var pairingModel: PairingFlowModel = PairingFlowModel(step: .entry(addressText: "", codeText: ""))

    private var isSheetPresented: Bool = false
    private var isShutDown: Bool = false
    private var attemptGeneration: UInt64 = 0
    private var lastAppliedSequence: UInt64 = 0
    private var draftAddress: String = ""
    private var draftCode: String = ""
    private var pendingParsedPairing: ParsedPairingInput?
    private var pairingOpenHandle: SignalingOpenHandle?
    private var inFlightTasks: [UInt64: Task<Void, Never>] = [:]
    private var pendingMetadataRecoveryAttempt: PendingMetadataRecoveryAttempt?
    private var metadataRetryTask: Task<Void, Never>?
    private var metadataRetryAttemptCount: Int = 0

    init(
        localID: DeviceID,
        localName: String,
        credentialCoordinator: iPadCredentialCoordinator,
        signalingDriver: any SenderSignalingClientDriving,
        onPairingModelChanged: @escaping @MainActor (PairingFlowModel) -> Void,
        onPeerUpdated: @escaping @MainActor (PeerRecord?, Bool) -> Void,
        onDismissRequested: @escaping @MainActor () -> Void,
        onMetadataRecoveryChanged: (@MainActor (Bool) -> Void)? = nil,
        onMetadataRecovered: (@MainActor () -> Void)? = nil,
        metadataRetryBaseDelayMs: UInt64 = 200
    ) {
        self.localID = localID
        self.localName = localName
        self.credentialCoordinator = credentialCoordinator
        self.signalingDriver = signalingDriver
        self.onPairingModelChanged = onPairingModelChanged
        self.onPeerUpdated = onPeerUpdated
        self.onDismissRequested = onDismissRequested
        self.onMetadataRecoveryChanged = onMetadataRecoveryChanged
        self.onMetadataRecovered = onMetadataRecovered
        self.metadataRetryBaseDelayMs = max(10, metadataRetryBaseDelayMs)
    }

    func shutdown() {
        isShutDown = true
        attemptGeneration &+= 1
        isSheetPresented = false
        pendingMetadataRecoveryAttempt = nil
        unconfirmedMacConfirmationRevision = nil
        lastConfirmedConnectionRevision = nil
        cancelMetadataRetry()
        pairingOpenHandle?.close()
        pairingOpenHandle = nil
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
        let coord = credentialCoordinator
        Task { await coord.shutdown() }
    }

    func clearPendingMacConfirmationIfConnected(revision: UUID? = nil) {
        if let revision {
            lastConfirmedConnectionRevision = revision
        } else if let currentRev = currentPeer?.revision {
            lastConfirmedConnectionRevision = currentRev
        }
        guard let unconfirmedRev = unconfirmedMacConfirmationRevision else { return }
        if let revision, revision != unconfirmedRev {
            return
        }
        let wasPending = pendingMacConfirmation
        unconfirmedMacConfirmationRevision = nil
        if wasPending {
            onPeerUpdated(currentPeer, false)
        }
    }

    func loadInitialCredential() {
        let coord = credentialCoordinator
        Task { @MainActor [weak self] in
            let result = await coord.loadInitial()
            guard let self, !self.isShutDown else { return }
            switch result {
            case let .loaded(seq, peer):
                guard self.acceptSequence(seq) else { return }
                self.markMetadataHealthy()
                self.currentPeer = peer
                if peer?.revision != self.unconfirmedMacConfirmationRevision {
                    self.unconfirmedMacConfirmationRevision = nil
                }
                self.onPeerUpdated(peer, self.pendingMacConfirmation)
            case let .failed(seq, authRev, _):
                guard self.acceptSequence(seq) else { return }
                if authRev != self.unconfirmedMacConfirmationRevision {
                    self.unconfirmedMacConfirmationRevision = nil
                }
                if self.currentPeer?.revision != authRev {
                    self.currentPeer = nil
                }
                self.markNeedsMetadataRecovery()
                self.onPeerUpdated(self.currentPeer, self.pendingMacConfirmation)
            }
        }
    }

    /// Retries UI metadata reload from the store immediately (invoked by Retry buttons and foreground wake).
    func retryMetadataRefresh() {
        guard !isShutDown else { return }
        metadataRetryTask?.cancel()
        metadataRetryTask = nil
        metadataRetryAttemptCount = 0
        Task { @MainActor [weak self] in
            await self?.performMetadataRefresh()
        }
    }

    /// Retries metadata reload only when a prior credential read failed (e.g. on foreground wake).
    func retryMetadataRefreshIfNeeded() {
        guard needsMetadataRecovery else { return }
        retryMetadataRefresh()
    }

    func removePairedMac() {
        guard let existing = currentPeer else { return }
        removePairedMac(revision: existing.revision)
    }

    /// Removes a specific credential revision and explicitly handles BOTH `.removed` and `.notFound`
    /// outcomes, preserving surviving `currentPeer` if a follow-up metadata read fails.
    func removePairedMac(revision: UUID) {
        let coord = credentialCoordinator
        Task { @MainActor [weak self] in
            let result = await coord.remove(revision: revision)
            guard let self, !self.isShutDown else { return }
            switch result {
            case let .removed(seq, activeRev, metadata),
                 let .notFound(seq, activeRev, metadata):
                guard self.acceptSequence(seq) else { return }
                self.applyMetadataOutcome(authoritativeRevision: activeRev, metadata: metadata)
            case .failed:
                // Store removal failed: preserve existing peer and machine credential.
                break
            }
        }
    }

    private func acceptSequence(_ seq: UInt64) -> Bool {
        guard seq > 0, seq >= lastAppliedSequence else { return false }
        lastAppliedSequence = seq
        return true
    }

    private func markMetadataHealthy() {
        let wasRecovering = needsMetadataRecovery
        needsMetadataRecovery = false
        cancelMetadataRetry()
        if wasRecovering {
            onMetadataRecoveryChanged?(false)
        }
        onMetadataRecovered?()
    }

    private func markNeedsMetadataRecovery() {
        let changed = !needsMetadataRecovery
        needsMetadataRecovery = true
        if changed {
            onMetadataRecoveryChanged?(true)
        }
        scheduleMetadataRetryIfNeeded()
    }

    private func cancelMetadataRetry() {
        metadataRetryTask?.cancel()
        metadataRetryTask = nil
        metadataRetryAttemptCount = 0
    }

    private func scheduleMetadataRetryIfNeeded() {
        guard !isShutDown, needsMetadataRecovery, metadataRetryTask == nil else { return }
        let shift = min(metadataRetryAttemptCount, 4)
        let delayMs = min(UInt64(3_000), metadataRetryBaseDelayMs << shift)
        metadataRetryAttemptCount &+= 1
        metadataRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int64(clamping: delayMs)))
            guard let self, !Task.isCancelled, !self.isShutDown else { return }
            self.metadataRetryTask = nil
            guard self.needsMetadataRecovery else { return }
            await self.performMetadataRefresh()
        }
    }

    private func performMetadataRefresh() async {
        let outcome = await credentialCoordinator.refreshMetadata()
        guard !isShutDown else { return }
        guard acceptSequence(outcome.sequence) else { return }
        applyMetadataOutcome(
            authoritativeRevision: outcome.authoritativeRevision,
            metadata: outcome.metadata
        )
    }

    private func applyMetadataOutcome(
        authoritativeRevision: UUID?,
        metadata: iPadCredentialCoordinator.MetadataRefreshResult
    ) {
        switch metadata {
        case .loaded(let peer):
            markMetadataHealthy()
            currentPeer = peer
            if peer?.revision != unconfirmedMacConfirmationRevision {
                unconfirmedMacConfirmationRevision = nil
            }
            let isPendingConfirmation = pendingMacConfirmation
            onPeerUpdated(peer, isPendingConfirmation)

            let recoveredPendingAttempt = pendingMetadataRecoveryAttempt
            pendingMetadataRecoveryAttempt = nil
            if let pending = recoveredPendingAttempt,
               isSheetPresented && pending.generation == attemptGeneration
            {
                if let matched = peer, matched.revision == pending.expectedRevision {
                    let macName = matched.name.isEmpty ? "Mac" : matched.name
                    let endpointStr = matched.endpoint ?? pending.endpoint.canonicalString
                    let stepResult: PairingResult = isPendingConfirmation
                        ? .pairedPendingMacConfirmation(macName: macName, endpoint: endpointStr)
                        : .paired(macName: macName, endpoint: endpointStr)
                    setPairingModel(PairingFlowModel(step: .result(stepResult), replacingMacName: nil))
                } else {
                    // Committed revision was superseded or removed before reload succeeded.
                    setPairingModel(
                        PairingFlowModel(step: .result(.connectionInterrupted), replacingMacName: peer?.name)
                    )
                }
            }

        case .refreshFailed:
            guard let authRev = authoritativeRevision else {
                // Launch read failure where authoritative revision is still unknown: keep retrying!
                currentPeer = nil
                unconfirmedMacConfirmationRevision = nil
                markNeedsMetadataRecovery()
                onPeerUpdated(nil, false)
                return
            }
            // Preserve revision-keyed pending confirmation whenever `authRev` still matches the
            // committed unconfirmed revision, even across repeated transient Keychain read failures.
            if authRev != unconfirmedMacConfirmationRevision {
                unconfirmedMacConfirmationRevision = nil
            }
            // Keep cached `currentPeer` ONLY when it matches the surviving authoritative revision;
            // clear it if it belonged to a replaced/removed revision so Start cannot use a dead peer.
            if currentPeer?.revision != authRev {
                currentPeer = nil
                markNeedsMetadataRecovery()
                onPeerUpdated(nil, false)
            } else {
                markNeedsMetadataRecovery()
                onPeerUpdated(currentPeer, pendingMacConfirmation)
            }
        }
    }

    func openPairing() {
        cancelPresentationAttempt()
        isSheetPresented = true
        draftAddress = ""
        draftCode = ""
        pendingParsedPairing = nil
        setPairingModel(
            PairingFlowModel(
                step: .entry(addressText: "", codeText: ""),
                replacingMacName: currentPeer?.name
            )
        )
    }

    func pasteWholeLine(_ raw: String) {
        switch PairingFlowModel.parseWholeLine(raw) {
        case .success(let parsed):
            draftAddress = parsed.usedDefaultPort ? parsed.endpoint.host : parsed.endpoint.canonicalString
            draftCode = parsed.code.formatted
            pendingParsedPairing = parsed
            setPairingModel(
                PairingFlowModel(
                    step: .entry(
                        addressText: draftAddress,
                        codeText: draftCode,
                        validationError: nil,
                        pasteNotice: "Pasted address and code from clipboard."
                    ),
                    replacingMacName: currentPeer?.name
                )
            )
        case .failure(let error):
            setPairingModel(
                PairingFlowModel(
                    step: .entry(
                        addressText: draftAddress,
                        codeText: draftCode,
                        validationError: error,
                        pasteNotice: nil
                    ),
                    replacingMacName: currentPeer?.name
                )
            )
        }
    }

    func submitEntry(address: String, code: String) {
        draftAddress = address
        draftCode = code
        switch PairingFlowModel.validateTyped(address: address, code: code) {
        case .success(let parsed):
            pendingParsedPairing = parsed
            setPairingModel(
                PairingFlowModel(
                    step: .confirmingDestination(
                        endpoint: parsed.endpoint,
                        usedDefaultPort: parsed.usedDefaultPort
                    ),
                    replacingMacName: currentPeer?.name
                )
            )
        case .failure(let error):
            pendingParsedPairing = nil
            setPairingModel(
                PairingFlowModel(
                    step: .entry(
                        addressText: address,
                        codeText: code,
                        validationError: error,
                        pasteNotice: nil
                    ),
                    replacingMacName: currentPeer?.name
                )
            )
        }
    }

    func editDestination() {
        cancelPresentationAttempt()
        setPairingModel(
            PairingFlowModel(
                step: .entry(
                    addressText: draftAddress,
                    codeText: draftCode,
                    validationError: nil,
                    pasteNotice: nil
                ),
                replacingMacName: currentPeer?.name
            )
        )
    }

    func confirmDestination(_ endpoint: PairingEndpoint) {
        guard let parsed = pendingParsedPairing, parsed.endpoint == endpoint else {
            editDestination()
            return
        }
        cancelPresentationAttempt()
        let attemptGen = attemptGeneration
        setPairingModel(
            PairingFlowModel(
                step: .connecting(endpoint: endpoint),
                replacingMacName: currentPeer?.name
            )
        )

        let handle = SignalingOpenHandle()
        pairingOpenHandle = handle
        let signalingDriver = self.signalingDriver
        let localID = self.localID
        let localName = self.localName
        let coord = self.credentialCoordinator
        // Route PairingInitiator's `replaceLocal` through the serialized coordinator store
        // so `.credential(active:)` reaches SenderMachine synchronously BEFORE PairDone is sent!
        let store = coord.coordinatedStore

        // Do NOT cancel this task on user cancellation/dismissal: `handle.close()` aborts
        // network I/O cleanly while allowing any already-committed local credential to return
        // `.completedUnconfirmedPairDone` and reconcile metadata unconditionally.
        let task = Task { [weak self] in
            let result = await signalingDriver.pair(
                endpoint: parsed.endpoint,
                code: parsed.code,
                localID: localID,
                localName: localName,
                store: store,
                handle: handle
            )

            switch result {
            case .completed(let revision, _):
                let reconciled = await coord.reconcileCommitted(expectedRevision: revision)
                await MainActor.run { [weak self] in
                    self?.finishAttempt(
                        generation: attemptGen,
                        expectedRevision: revision,
                        reconciled: reconciled,
                        unconfirmedPairDone: false,
                        endpoint: parsed.endpoint
                    )
                }

            case .completedUnconfirmedPairDone(let revision, _, _):
                let reconciled = await coord.reconcileCommitted(expectedRevision: revision)
                await MainActor.run { [weak self] in
                    self?.finishAttempt(
                        generation: attemptGen,
                        expectedRevision: revision,
                        reconciled: reconciled,
                        unconfirmedPairDone: true,
                        endpoint: parsed.endpoint
                    )
                }

            case .failed(let failure):
                await MainActor.run { [weak self] in
                    self?.finishFailedAttempt(
                        generation: attemptGen,
                        failure: failure,
                        endpoint: parsed.endpoint
                    )
                }
            }
        }
        inFlightTasks[attemptGen] = task
    }

    func cancelPairing() {
        cancelPresentationAttempt()
        isSheetPresented = false
        onDismissRequested()
    }

    func closePairing() {
        cancelPresentationAttempt()
        isSheetPresented = false
        onDismissRequested()
    }

    /// Routed from SwiftUI `.sheet(onDismiss:)` so interactive swipe-down dismissal follows the
    /// exact same cancellation path as the explicit Cancel button.
    func handleSheetDismissed() {
        guard isSheetPresented || pairingOpenHandle != nil else { return }
        cancelPresentationAttempt()
        isSheetPresented = false
    }

    private func setPairingModel(_ model: PairingFlowModel) {
        pairingModel = model
        onPairingModelChanged(model)
    }

    private func cancelPresentationAttempt() {
        attemptGeneration &+= 1
        pendingMetadataRecoveryAttempt = nil
        pairingOpenHandle?.close()
        pairingOpenHandle = nil
    }

    private func finishAttempt(
        generation: UInt64,
        expectedRevision: UUID,
        reconciled: iPadCredentialCoordinator.ReconcileResult,
        unconfirmedPairDone: Bool,
        endpoint: PairingEndpoint
    ) {
        inFlightTasks.removeValue(forKey: generation)
        if generation == attemptGeneration {
            pairingOpenHandle = nil
        }
        guard !isShutDown else { return }

        // Always update local peer metadata from the reconciled Keychain state, even if
        // the pairing sheet was cancelled or dismissed after commit.
        switch reconciled {
        case let .reconciled(seq, actualActive, matchedExpected):
            if acceptSequence(seq) {
                markMetadataHealthy()
                currentPeer = actualActive
                if let matched = matchedExpected {
                    unconfirmedMacConfirmationRevision = (unconfirmedPairDone && lastConfirmedConnectionRevision != matched.revision)
                        ? matched.revision
                        : nil
                } else if actualActive?.revision != unconfirmedMacConfirmationRevision {
                    unconfirmedMacConfirmationRevision = nil
                }
                onPeerUpdated(actualActive, pendingMacConfirmation)
            } else if unconfirmedPairDone,
                      currentPeer?.revision == expectedRevision,
                      lastConfirmedConnectionRevision != expectedRevision
            {
                unconfirmedMacConfirmationRevision = expectedRevision
                onPeerUpdated(currentPeer, true)
            }

            // Suppress obsolete presentation updates if this attempt was superseded or dismissed.
            guard generation == attemptGeneration, isSheetPresented else { return }

            if let matched = matchedExpected {
                let macName = matched.name.isEmpty ? "Mac" : matched.name
                let endpointStr = matched.endpoint ?? endpoint.canonicalString
                let stepResult: PairingResult = (unconfirmedPairDone && lastConfirmedConnectionRevision != matched.revision)
                    ? .pairedPendingMacConfirmation(macName: macName, endpoint: endpointStr)
                    : .paired(macName: macName, endpoint: endpointStr)
                setPairingModel(PairingFlowModel(step: .result(stepResult), replacingMacName: nil))
            } else {
                // Never fall back to an arbitrary other active credential when expectedRevision is missing.
                setPairingModel(
                    PairingFlowModel(step: .result(.storageFailed), replacingMacName: currentPeer?.name)
                )
            }

        case let .metadataRefreshFailed(seq, authoritativeRevision, _):
            // The new pairing committed locally and already became authoritative. Preserve
            // confirmation status keyed by committed revision independently of sheet presentation
            // BEFORE checking `isSheetPresented`, so closing/dismissing the sheet before recovery
            // keeps the warning once metadata reloads.
            if acceptSequence(seq) {
                if authoritativeRevision == expectedRevision {
                    unconfirmedMacConfirmationRevision = (unconfirmedPairDone && lastConfirmedConnectionRevision != expectedRevision)
                        ? expectedRevision
                        : nil
                } else if authoritativeRevision != unconfirmedMacConfirmationRevision {
                    unconfirmedMacConfirmationRevision = nil
                }
                if currentPeer?.revision != authoritativeRevision {
                    currentPeer = nil
                    onPeerUpdated(nil, false)
                } else {
                    onPeerUpdated(currentPeer, pendingMacConfirmation)
                }
                if authoritativeRevision != nil {
                    markNeedsMetadataRecovery()
                }
            } else if unconfirmedPairDone,
                      currentPeer?.revision == expectedRevision,
                      lastConfirmedConnectionRevision != expectedRevision
            {
                unconfirmedMacConfirmationRevision = expectedRevision
                onPeerUpdated(currentPeer, true)
            }
            guard generation == attemptGeneration, isSheetPresented else { return }
            if authoritativeRevision == expectedRevision {
                pendingMetadataRecoveryAttempt = PendingMetadataRecoveryAttempt(
                    generation: generation,
                    expectedRevision: expectedRevision,
                    endpoint: endpoint
                )
                setPairingModel(
                    PairingFlowModel(
                        step: .result(
                            .pairedMetadataUnavailable(
                                endpoint: endpoint.canonicalString,
                                pendingMacConfirmation: unconfirmedPairDone
                            )
                        ),
                        replacingMacName: nil
                    )
                )
            } else {
                setPairingModel(
                    PairingFlowModel(step: .result(.connectionInterrupted), replacingMacName: currentPeer?.name)
                )
            }
        }
    }

    private func finishFailedAttempt(
        generation: UInt64,
        failure: PairingClientFailure,
        endpoint: PairingEndpoint
    ) {
        inFlightTasks.removeValue(forKey: generation)
        if generation == attemptGeneration {
            pairingOpenHandle = nil
        }
        guard !isShutDown, generation == attemptGeneration, isSheetPresented else { return }
        let uiResult = Self.mapPairingClientFailure(failure, endpoint: endpoint.canonicalString)
        setPairingModel(
            PairingFlowModel(
                step: .result(uiResult),
                replacingMacName: currentPeer?.name
            )
        )
    }

    private static func mapPairingClientFailure(_ failure: PairingClientFailure, endpoint: String) -> PairingResult {
        switch failure {
        case .rejected(.failed), .badTag, .invalidKey:
            return .wrongCode
        case .rejected(.expiredOrNoCode):
            return .codeExpired
        case .rejected(.busy):
            return .macBusy
        case .rejected(.storage), .storageFailed:
            return .storageFailed
        case .timeout, .unavailable:
            return .macNotReachable(endpoint: endpoint)
        case .malformed, .cancelled, .boundaryViolation:
            return .connectionInterrupted
        }
    }
}
