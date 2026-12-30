// SPDX-License-Identifier: MIT

import Foundation

// MARK: - Pairing Failure

public enum PairingFailure: Error, Equatable, Sendable {
    case rejected(PairRejectReason)
    case badTag
    case invalidKey
    case malformed
    case timeout
    case storageFailed
    case cancelled
    case expired
}

// MARK: - Pairing Initiator (Side I, Pure State, No Sockets)

public enum PairingInitiatorAction: Equatable, Sendable {
    case sendFrame(frameBytes: Data, wait: FrameWait)
    case completed(revision: UUID, sendPairDoneBytes: Data)
    case failed(PairingFailure)
}

public struct PairingInitiator: CustomStringConvertible, CustomDebugStringConvertible {
    public enum Phase: Equatable, Sendable {
        case initial
        case awaitingPairResp
        case awaitingPairConfirmR
        case completed(revision: UUID)
        case failed(PairingFailure)
    }

    public let localID: DeviceID
    public let localName: String
    public let endpoint: PairingEndpoint
    private let code: PairingCode
    private let store: any PairingStore
    private let random: any RandomSource
    private let newRevision: () -> UUID

    public private(set) var phase: Phase = .initial
    public private(set) var activeWait: FrameWait?
    private var nextWaitToken: UInt64 = 1

    private var ephemeralPrivateKey: Data?
    private var rawA: Data?
    private var responderID: DeviceID?
    private var responderName: String?
    private var schedule: PairingKeySchedule?

    public var description: String {
        "PairingInitiator(phase: \(phase), endpoint: \(endpoint.canonicalString))"
    }

    public var debugDescription: String { description }

    public init(
        localID: DeviceID,
        localName: String,
        endpoint: PairingEndpoint,
        code: PairingCode,
        store: any PairingStore,
        random: any RandomSource = SystemRandomSource(),
        newRevision: @escaping () -> UUID = UUID.init
    ) {
        self.localID = localID
        self.localName = localName
        self.endpoint = endpoint
        self.code = code
        self.store = store
        self.random = random
        self.newRevision = newRevision
    }

    public mutating func start(nowMs: UInt64) -> PairingInitiatorAction {
        guard phase == .initial else {
            return fail(.malformed)
        }
        guard StrictUTF8.validateDeviceName(localName) != nil else {
            return fail(.malformed)
        }
        guard let skI = try? random.bytes(count: Timing.ephemeralKeyBytes),
              let epkI = try? WireCrypto.x25519PublicKey(rawPrivateKey: skI),
              let nI = try? random.bytes(count: Timing.nonceBytes),
              let payloadA = try? PairingParticipantPayload(
                  id: localID,
                  name: localName,
                  ephemeralPublicKey: epkI,
                  nonce: nI
              ),
              let frameBytes = try? PairInitMessage(payload: payloadA).encodeFrame() else {
            return fail(.malformed)
        }

        self.ephemeralPrivateKey = skI
        self.rawA = payloadA.rawBytes
        self.phase = .awaitingPairResp
        let wait = armWait(nowMs: nowMs)
        return .sendFrame(frameBytes: frameBytes, wait: wait)
    }

    public mutating func receive(rawFrame: Data, nowMs: UInt64) -> PairingInitiatorAction {
        guard let frame = try? FrameCodec.decodeSingle(rawFrame) else {
            return fail(.malformed)
        }
        return receive(frame, nowMs: nowMs)
    }

    public mutating func receive(_ frame: WireFrame, nowMs: UInt64) -> PairingInitiatorAction {
        switch phase {
        case .awaitingPairResp:
            return handlePairResp(frame, nowMs: nowMs)
        case .awaitingPairConfirmR:
            return handlePairConfirmR(frame, nowMs: nowMs)
        case .initial, .completed, .failed:
            return fail(.malformed)
        }
    }

    @discardableResult
    public mutating func handleWaitTimeout(token: UInt64, nowMs: UInt64) -> Bool {
        guard let wait = activeWait,
              wait.token == token,
              nowMs >= wait.deadlineMs else {
            return false
        }
        activeWait = nil
        phase = .failed(.timeout)
        return true
    }

    private mutating func handlePairResp(_ frame: WireFrame, nowMs: UInt64) -> PairingInitiatorAction {
        if let wait = activeWait, nowMs >= wait.deadlineMs {
            return fail(.timeout)
        }
        activeWait = nil

        if frame.rawType == FrameType.pairReject.rawValue {
            guard let reject = try? PairRejectMessage.decode(frame) else {
                return fail(.malformed)
            }
            return fail(.rejected(reject.reason))
        }

        guard let resp = try? PairRespMessage.decode(frame),
              let skI = ephemeralPrivateKey,
              let rawA else {
            return fail(.malformed)
        }

        let keySchedule: PairingKeySchedule
        do {
            keySchedule = try PairingKeySchedule(
                ownPrivateKey: skI,
                peerPublicKey: resp.payload.ephemeralPublicKey,
                rawA: rawA,
                rawB: resp.payload.rawBytes,
                code: code
            )
        } catch {
            return fail(.invalidKey)
        }

        guard let confirmI = try? PairConfirmIMessage(tagI: keySchedule.tagI),
              let frameBytes = try? confirmI.encodeFrame() else {
            return fail(.malformed)
        }

        self.responderID = resp.payload.id
        self.responderName = resp.payload.name
        self.schedule = keySchedule
        self.phase = .awaitingPairConfirmR
        let wait = armWait(nowMs: nowMs)
        return .sendFrame(frameBytes: frameBytes, wait: wait)
    }

    private mutating func handlePairConfirmR(_ frame: WireFrame, nowMs: UInt64) -> PairingInitiatorAction {
        if let wait = activeWait, nowMs >= wait.deadlineMs {
            return fail(.timeout)
        }
        activeWait = nil

        if frame.rawType == FrameType.pairReject.rawValue {
            guard let reject = try? PairRejectMessage.decode(frame) else {
                return fail(.malformed)
            }
            return fail(.rejected(reject.reason))
        }

        guard let confirmR = try? PairConfirmRMessage.decode(frame),
              let schedule,
              let idR = responderID,
              let nameR = responderName else {
            return fail(.malformed)
        }

        // Verify BOTH tagR and tagKR in constant time before touching the store.
        guard schedule.verifyResponderTags(tagR: confirmR.tagR, tagKR: confirmR.tagKR) else {
            return fail(.badTag)
        }

        let revision = newRevision()
        guard let record = PeerRecord(
            id: idR,
            revision: revision,
            name: nameR,
            key: schedule.pairingKey,
            endpoint: endpoint.canonicalString
        ) else {
            return fail(.malformed)
        }

        // Atomically save K and endpoint BEFORE sending PairDone.
        do {
            try store.replaceLocal(record)
        } catch {
            // Preserve previous record and close without sending PairDone.
            return fail(.storageFailed)
        }

        guard let pairDone = try? PairDoneMessage(tagKI: schedule.tagKI),
              let pairDoneBytes = try? pairDone.encodeFrame() else {
            return fail(.malformed)
        }

        self.phase = .completed(revision: revision)
        return .completed(revision: revision, sendPairDoneBytes: pairDoneBytes)
    }

    private mutating func armWait(nowMs: UInt64) -> FrameWait {
        let token = nextWaitToken
        nextWaitToken += 1
        let wait = FrameWait(token: token, deadlineMs: nowMs &+ Timing.frameWaitTimeoutMs)
        activeWait = wait
        return wait
    }

    private mutating func fail(_ reason: PairingFailure) -> PairingInitiatorAction {
        activeWait = nil
        phase = .failed(reason)
        return .failed(reason)
    }
}

// MARK: - Pairing Responder (Side R, Pure State, No Sockets)

public struct ActivePairingCodeInfo: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let token: UInt64
    public let code: PairingCode
    public let issuedAtMs: UInt64
    public let expiresAtMs: UInt64

    public var description: String {
        "ActivePairingCodeInfo(token: \(token), expiresAtMs: \(expiresAtMs))"
    }

    public var debugDescription: String { description }
}

public enum PairingResponderAction: Equatable, Sendable {
    case sendFrame(exchangeID: UUID, frameBytes: Data, wait: FrameWait)
    case sendRejectAndClose(exchangeID: UUID, reason: PairRejectReason, frameBytes: Data)
    case closeExchange(exchangeID: UUID, failure: PairingFailure)
    case ignoreSource(exchangeID: UUID)
    case codeExpired(codeToken: UInt64)
    case codeVoided(codeToken: UInt64)
    case stagedPending(codeToken: UInt64, revision: UUID, expires: Date)
    case promoted(revision: UUID, invalidatedRevisions: [UUID])
}

public enum PairingForgetOutcome: Equatable, Sendable {
    case removed(
        revision: UUID,
        activeRevision: UUID?,
        cancelledExchangeID: UUID?,
        cancelledCodeToken: UInt64?
    )
    case notMatched(activeRevision: UUID?)
}

/// Pure-state pairing responder for side R (Mac).
/// Enforces single concurrent exchange admission, code expiry/cancellation/regeneration,
/// per-source (5) and total (20) failed-proof limits, zero code-derived proof before tagI,
/// atomic pending staging + code consumption, and atomic promotion on PairDone.
public struct PairingResponder: CustomStringConvertible, CustomDebugStringConvertible {
    private struct CodeState {
        let token: UInt64
        let code: PairingCode
        let issuedAtMs: UInt64
        let expiresAtMs: UInt64
        var failuresBySource: [String: Int] = [:]
        var totalFailures: Int = 0
    }

    private enum ExchangePhase {
        case awaitingPairConfirmI(peerID: DeviceID, peerName: String, schedule: PairingKeySchedule)
        case awaitingPairDone(pendingRevision: UUID, pendingExpires: Date, schedule: PairingKeySchedule)
    }

    private struct ActiveExchange {
        let id: UUID
        let codeToken: UInt64
        let source: String
        var phase: ExchangePhase
        var wait: FrameWait
    }

    public let localID: DeviceID
    public let localName: String
    private let store: any PairingStore
    private let random: any RandomSource
    private let newRevision: () -> UUID

    private var activeCode: CodeState?
    private var activeExchange: ActiveExchange?
    private var nextCodeToken: UInt64 = 1
    private var nextWaitToken: UInt64 = 1

    public var hasActiveCode: Bool { activeCode != nil }
    public var activeCodeInfo: ActivePairingCodeInfo? {
        guard let c = activeCode else { return nil }
        return ActivePairingCodeInfo(
            token: c.token,
            code: c.code,
            issuedAtMs: c.issuedAtMs,
            expiresAtMs: c.expiresAtMs
        )
    }
    public var activeExchangeID: UUID? { activeExchange?.id }
    public var currentTotalFailures: Int { activeCode?.totalFailures ?? 0 }

    public func failureCount(forSource source: String) -> Int {
        activeCode?.failuresBySource[source, default: 0] ?? 0
    }

    public func isSourceIgnored(_ source: String) -> Bool {
        failureCount(forSource: source) >= Timing.maxPairingFailuresPerSource
    }

    public var description: String {
        "PairingResponder(hasCode: \(activeCode != nil), hasExchange: \(activeExchange != nil))"
    }

    public var debugDescription: String { description }

    public init(
        localID: DeviceID,
        localName: String,
        store: any PairingStore,
        random: any RandomSource = SystemRandomSource(),
        newRevision: @escaping () -> UUID = UUID.init
    ) {
        self.localID = localID
        self.localName = localName
        self.store = store
        self.random = random
        self.newRevision = newRevision
    }

    /// Issues a new pairing code, invalidating any prior code and closing any unfinished exchange.
    public mutating func issueCode(
        nowMs: UInt64,
        explicitCode: PairingCode? = nil
    ) throws -> (info: ActivePairingCodeInfo, actions: [PairingResponderAction]) {
        guard StrictUTF8.validateDeviceName(localName) != nil else {
            throw PairingMessageError.invalidName
        }
        var actions: [PairingResponderAction] = []
        if let exchange = activeExchange {
            activeExchange = nil
            actions.append(.closeExchange(exchangeID: exchange.id, failure: .cancelled))
        }

        let code = try explicitCode ?? PairingCode.generate(using: random)
        let token = nextCodeToken
        nextCodeToken += 1
        let expiresAtMs = nowMs &+ Timing.pairingCodeLifetimeMs
        activeCode = CodeState(
            token: token,
            code: code,
            issuedAtMs: nowMs,
            expiresAtMs: expiresAtMs
        )
        let info = ActivePairingCodeInfo(
            token: token,
            code: code,
            issuedAtMs: nowMs,
            expiresAtMs: expiresAtMs
        )
        return (info, actions)
    }

    /// Cancels the active pairing code and closes any unfinished exchange.
    public mutating func cancelCode() -> [PairingResponderAction] {
        var actions: [PairingResponderAction] = []
        activeCode = nil
        if let exchange = activeExchange {
            activeExchange = nil
            actions.append(.closeExchange(exchangeID: exchange.id, failure: .cancelled))
        }
        return actions
    }

    /// Handles a scheduled code-expiry callback, ignoring stale code tokens.
    public mutating func handleCodeExpiry(codeToken: UInt64, nowMs: UInt64) -> [PairingResponderAction] {
        guard let code = activeCode,
              code.token == codeToken,
              nowMs >= code.expiresAtMs else {
            return []
        }
        return expireCurrentCode()
    }

    /// Checks code expiry and active exchange frame wait deadlines at `nowMs`.
    public mutating func tick(nowMs: UInt64) -> [PairingResponderAction] {
        var actions: [PairingResponderAction] = []
        if let code = activeCode, nowMs >= code.expiresAtMs {
            actions.append(contentsOf: expireCurrentCode())
        }
        if let exchange = activeExchange, nowMs >= exchange.wait.deadlineMs {
            actions.append(contentsOf: handleWaitTimeout(
                exchangeID: exchange.id,
                waitToken: exchange.wait.token,
                nowMs: nowMs
            ))
        }
        return actions
    }

    /// Admits a newly arrived pairing connection on its first raw frame.
    /// When admission is refused (busy or expired/no code), replies `PairReject(.busy)` or
    /// `PairReject(.expiredOrNoCode)` only on a valid `PairInit`, without taking the exchange slot.
    public mutating func admitConnection(
        exchangeID: UUID,
        source: String,
        rawFrame: Data,
        nowMs: UInt64
    ) -> [PairingResponderAction] {
        guard let frame = try? FrameCodec.decodeSingle(rawFrame) else {
            return handleMalformedAdmission(exchangeID: exchangeID, source: source, nowMs: nowMs)
        }
        return admitConnection(
            exchangeID: exchangeID,
            source: source,
            frame: frame,
            nowMs: nowMs
        )
    }

    /// Admits a newly arrived pairing connection on its first decoded frame.
    /// When admission is refused (busy or expired/no code), replies `PairReject(.busy)` or
    /// `PairReject(.expiredOrNoCode)` only on a valid `PairInit`, without taking the exchange slot.
    public mutating func admitConnection(
        exchangeID: UUID,
        source: String,
        frame: WireFrame,
        nowMs: UInt64
    ) -> [PairingResponderAction] {
        var actions: [PairingResponderAction] = []
        if let code = activeCode, nowMs >= code.expiresAtMs {
            actions.append(contentsOf: expireCurrentCode())
        }

        if let code = activeCode, code.failuresBySource[source, default: 0] >= Timing.maxPairingFailuresPerSource {
            actions.append(.ignoreSource(exchangeID: exchangeID))
            return actions
        }

        // Refused admission: decide busy / expiredOrNoCode only on a valid PairInit, without taking the exchange slot.
        if activeExchange != nil {
            if (try? PairInitMessage.decode(frame)) != nil {
                // Busy leaves the code and active exchange untouched.
                actions.append(makeRejectAction(exchangeID: exchangeID, reason: .busy))
            } else {
                actions.append(.closeExchange(exchangeID: exchangeID, failure: .malformed))
            }
            return actions
        }

        guard activeCode != nil else {
            if (try? PairInitMessage.decode(frame)) != nil {
                actions.append(makeRejectAction(exchangeID: exchangeID, reason: .expiredOrNoCode))
            } else {
                actions.append(.closeExchange(exchangeID: exchangeID, failure: .malformed))
            }
            return actions
        }

        actions.append(contentsOf: processPairInit(
            exchangeID: exchangeID,
            source: source,
            frame: frame,
            nowMs: nowMs
        ))
        return actions
    }

    /// Processes a subsequent raw wire frame for the currently admitted pairing exchange,
    /// scoped by its current `exchangeID` and `waitToken`.
    /// A frame from any other exchange or stale wait token returns no action and changes no counter.
    public mutating func receiveFrame(
        exchangeID: UUID,
        waitToken: UInt64,
        rawFrame: Data,
        nowMs: UInt64,
        wallNow: Date
    ) -> [PairingResponderAction] {
        guard let exchange = activeExchange,
              exchange.id == exchangeID,
              exchange.wait.token == waitToken else {
            return []
        }

        if let code = activeCode, nowMs >= code.expiresAtMs {
            return expireCurrentCode()
        }

        if nowMs >= exchange.wait.deadlineMs {
            return handleWaitTimeout(
                exchangeID: exchange.id,
                waitToken: exchange.wait.token,
                nowMs: nowMs
            )
        }

        guard let frame = try? FrameCodec.decodeSingle(rawFrame) else {
            activeExchange = nil
            var actions: [PairingResponderAction] = [
                .closeExchange(exchangeID: exchange.id, failure: .malformed),
            ]
            switch exchange.phase {
            case .awaitingPairConfirmI:
                actions.append(contentsOf: recordFailure(source: exchange.source, codeToken: exchange.codeToken))
            case .awaitingPairDone:
                break
            }
            return actions
        }

        return processActiveExchangeFrame(
            exchange: exchange,
            frame: frame,
            nowMs: nowMs,
            wallNow: wallNow
        )
    }

    /// Processes a subsequent decoded wire frame for the currently admitted pairing exchange,
    /// scoped by its current `exchangeID` and `waitToken`.
    /// A frame from any other exchange or stale wait token returns no action and changes no counter.
    public mutating func receiveFrame(
        exchangeID: UUID,
        waitToken: UInt64,
        frame: WireFrame,
        nowMs: UInt64,
        wallNow: Date
    ) -> [PairingResponderAction] {
        guard let exchange = activeExchange,
              exchange.id == exchangeID,
              exchange.wait.token == waitToken else {
            return []
        }

        if let code = activeCode, nowMs >= code.expiresAtMs {
            return expireCurrentCode()
        }

        if nowMs >= exchange.wait.deadlineMs {
            return handleWaitTimeout(
                exchangeID: exchange.id,
                waitToken: exchange.wait.token,
                nowMs: nowMs
            )
        }

        return processActiveExchangeFrame(
            exchange: exchange,
            frame: frame,
            nowMs: nowMs,
            wallNow: wallNow
        )
    }

    /// Handles a 5-second frame wait expiry (including after partial reads), scoped by exchangeID and waitToken.
    public mutating func handleWaitTimeout(
        exchangeID: UUID,
        waitToken: UInt64,
        nowMs: UInt64
    ) -> [PairingResponderAction] {
        guard let exchange = activeExchange,
              exchange.id == exchangeID,
              exchange.wait.token == waitToken,
              nowMs >= exchange.wait.deadlineMs else {
            return []
        }

        if let code = activeCode, nowMs >= code.expiresAtMs {
            return expireCurrentCode()
        }

        activeExchange = nil
        var actions: [PairingResponderAction] = []
        actions.append(.closeExchange(exchangeID: exchangeID, failure: .timeout))

        // Timed-out attempts before code consumption count as failed initiator proofs.
        switch exchange.phase {
        case .awaitingPairConfirmI:
            actions.append(contentsOf: recordFailure(source: exchange.source, codeToken: exchange.codeToken))
        case .awaitingPairDone:
            // Code was already consumed and pending record remains staged for 10 min.
            break
        }
        return actions
    }

    /// Handles a TCP stream that ended or was cancelled, scoped by exchangeID and waitToken.
    /// Stale id or token produces no action. Before code consumption, releases the exchange,
    /// keeps the code, and counts one failed attempt for that source. After PairConfirmR,
    /// releases the exchange, keeps the staged pending record, and counts nothing.
    public mutating func abort(
        exchangeID: UUID,
        waitToken: UInt64,
        nowMs: UInt64
    ) -> [PairingResponderAction] {
        guard let exchange = activeExchange,
              exchange.id == exchangeID,
              exchange.wait.token == waitToken else {
            return []
        }

        if let code = activeCode, nowMs >= code.expiresAtMs {
            return expireCurrentCode()
        }

        activeExchange = nil
        var actions: [PairingResponderAction] = [
            .closeExchange(exchangeID: exchangeID, failure: .cancelled),
        ]

        switch exchange.phase {
        case .awaitingPairConfirmI:
            actions.append(contentsOf: recordFailure(source: exchange.source, codeToken: exchange.codeToken))
        case .awaitingPairDone:
            // Code was already consumed and pending record remains staged for 10 min.
            break
        }
        return actions
    }

    /// Explicit forget: conditionally removes the selected revision, cancels pairing and
    /// clears any associated pending replacement in the same store transaction.
    public mutating func forget(revision: UUID) throws -> PairingForgetOutcome {
        // Persist conditional removal + pending clear in one atomic store transaction first;
        // if storage fails, nothing in memory or store changes.
        let removal = try store.remove(revision: revision, clearPending: true)
        switch removal {
        case let .notFound(activeRevision):
            return .notMatched(activeRevision: activeRevision)
        case let .removed(activeRevision):
            let cancelledCode = activeCode?.token
            let cancelledExchange = activeExchange?.id
            activeCode = nil
            activeExchange = nil
            return .removed(
                revision: revision,
                activeRevision: activeRevision,
                cancelledExchangeID: cancelledExchange,
                cancelledCodeToken: cancelledCode
            )
        }
    }

    // MARK: - Private Exchange Handlers

    private mutating func handleMalformedAdmission(
        exchangeID: UUID,
        source: String,
        nowMs: UInt64
    ) -> [PairingResponderAction] {
        var actions: [PairingResponderAction] = []
        if let code = activeCode, nowMs >= code.expiresAtMs {
            actions.append(contentsOf: expireCurrentCode())
        }

        if let code = activeCode, code.failuresBySource[source, default: 0] >= Timing.maxPairingFailuresPerSource {
            actions.append(.ignoreSource(exchangeID: exchangeID))
            return actions
        }

        actions.append(.closeExchange(exchangeID: exchangeID, failure: .malformed))
        if activeExchange == nil, let code = activeCode {
            actions.append(contentsOf: recordFailure(source: source, codeToken: code.token))
        }
        return actions
    }

    private mutating func processActiveExchangeFrame(
        exchange: ActiveExchange,
        frame: WireFrame,
        nowMs: UInt64,
        wallNow: Date
    ) -> [PairingResponderAction] {
        switch exchange.phase {
        case let .awaitingPairConfirmI(peerID, peerName, schedule):
            return processPairConfirmI(
                exchange: exchange,
                peerID: peerID,
                peerName: peerName,
                schedule: schedule,
                frame: frame,
                nowMs: nowMs,
                wallNow: wallNow
            )
        case let .awaitingPairDone(pendingRevision, pendingExpires, schedule):
            return processPairDone(
                exchange: exchange,
                pendingRevision: pendingRevision,
                pendingExpires: pendingExpires,
                schedule: schedule,
                frame: frame,
                wallNow: wallNow
            )
        }
    }

    private mutating func processPairInit(
        exchangeID: UUID,
        source: String,
        frame: WireFrame,
        nowMs: UInt64
    ) -> [PairingResponderAction] {
        guard let code = activeCode, nowMs < code.expiresAtMs else {
            activeExchange = nil
            if (try? PairInitMessage.decode(frame)) != nil {
                return [makeRejectAction(exchangeID: exchangeID, reason: .expiredOrNoCode)]
            }
            return [.closeExchange(exchangeID: exchangeID, failure: .malformed)]
        }

        let pairInit: PairInitMessage
        do {
            pairInit = try PairInitMessage.decode(frame)
        } catch {
            activeExchange = nil
            var actions: [PairingResponderAction] = [.closeExchange(exchangeID: exchangeID, failure: .malformed)]
            actions.append(contentsOf: recordFailure(source: source, codeToken: code.token))
            return actions
        }

        guard let skR = try? random.bytes(count: Timing.ephemeralKeyBytes),
              let epkR = try? WireCrypto.x25519PublicKey(rawPrivateKey: skR),
              let nR = try? random.bytes(count: Timing.nonceBytes),
              let payloadB = try? PairingParticipantPayload(
                  id: localID,
                  name: localName,
                  ephemeralPublicKey: epkR,
                  nonce: nR
              ),
              let respBytes = try? PairRespMessage(payload: payloadB).encodeFrame() else {
            activeExchange = nil
            return [.closeExchange(exchangeID: exchangeID, failure: .malformed)]
        }

        let schedule: PairingKeySchedule
        do {
            schedule = try PairingKeySchedule(
                ownPrivateKey: skR,
                peerPublicKey: pairInit.payload.ephemeralPublicKey,
                rawA: pairInit.payload.rawBytes,
                rawB: payloadB.rawBytes,
                code: code.code
            )
        } catch {
            // Invalid peer epk / all-zero Z counts as a failed initiator proof; send no code-derived proof.
            activeExchange = nil
            var actions: [PairingResponderAction] = [makeRejectAction(exchangeID: exchangeID, reason: .failed)]
            actions.append(contentsOf: recordFailure(source: source, codeToken: code.token))
            return actions
        }

        // Send PairResp containing NO code-derived proof.
        let wait = nextWait(nowMs: nowMs)
        activeExchange = ActiveExchange(
            id: exchangeID,
            codeToken: code.token,
            source: source,
            phase: .awaitingPairConfirmI(
                peerID: pairInit.payload.id,
                peerName: pairInit.payload.name,
                schedule: schedule
            ),
            wait: wait
        )
        return [.sendFrame(exchangeID: exchangeID, frameBytes: respBytes, wait: wait)]
    }

    private mutating func processPairConfirmI(
        exchange: ActiveExchange,
        peerID: DeviceID,
        peerName: String,
        schedule: PairingKeySchedule,
        frame: WireFrame,
        nowMs: UInt64,
        wallNow: Date
    ) -> [PairingResponderAction] {
        // Recheck code still active, matches token, and unexpired.
        guard let code = activeCode,
              code.token == exchange.codeToken,
              nowMs < code.expiresAtMs else {
            activeExchange = nil
            var actions: [PairingResponderAction] = []
            if activeCode != nil, nowMs >= activeCode!.expiresAtMs {
                actions.append(contentsOf: expireCurrentCode())
            }
            actions.append(makeRejectAction(exchangeID: exchange.id, reason: .expiredOrNoCode))
            return actions
        }

        let confirmI: PairConfirmIMessage
        do {
            confirmI = try PairConfirmIMessage.decode(frame)
        } catch {
            activeExchange = nil
            var actions: [PairingResponderAction] = [.closeExchange(exchangeID: exchange.id, failure: .malformed)]
            actions.append(contentsOf: recordFailure(source: exchange.source, codeToken: exchange.codeToken))
            return actions
        }

        // Constant-time verification of tagI BEFORE sending any code-derived proof.
        guard schedule.verifyTagI(confirmI.tagI) else {
            activeExchange = nil
            var actions: [PairingResponderAction] = [makeRejectAction(exchangeID: exchange.id, reason: .failed)]
            actions.append(contentsOf: recordFailure(source: exchange.source, codeToken: exchange.codeToken))
            return actions
        }

        // Recheck code after tagI validation, stage pending atomically, consume code, send PairConfirmR.
        guard let verifiedCode = activeCode,
              verifiedCode.token == exchange.codeToken,
              nowMs < verifiedCode.expiresAtMs else {
            activeExchange = nil
            return [makeRejectAction(exchangeID: exchange.id, reason: .expiredOrNoCode)]
        }

        let pendingRevision = newRevision()
        let pendingExpires = wallNow.addingTimeInterval(Double(Timing.pendingCredentialLifetimeMs) / 1000.0)
        guard let pendingRecord = PeerRecord(
            id: peerID,
            revision: pendingRevision,
            name: peerName,
            key: schedule.pairingKey,
            endpoint: nil
        ) else {
            activeExchange = nil
            return [makeRejectAction(exchangeID: exchange.id, reason: .storage)]
        }

        do {
            try store.stage(pendingRecord, expires: pendingExpires)
        } catch {
            // Storage failure returns 4 and preserves code and records.
            activeExchange = nil
            return [makeRejectAction(exchangeID: exchange.id, reason: .storage)]
        }

        guard let confirmR = try? PairConfirmRMessage(tagR: schedule.tagR, tagKR: schedule.tagKR),
              let confirmRBytes = try? confirmR.encodeFrame() else {
            activeExchange = nil
            return [makeRejectAction(exchangeID: exchange.id, reason: .storage)]
        }

        // Consume code only after pending record is durably staged.
        activeCode = nil

        let wait = nextWait(nowMs: nowMs)
        activeExchange = ActiveExchange(
            id: exchange.id,
            codeToken: exchange.codeToken,
            source: exchange.source,
            phase: .awaitingPairDone(
                pendingRevision: pendingRevision,
                pendingExpires: pendingExpires,
                schedule: schedule
            ),
            wait: wait
        )
        return [
            .stagedPending(codeToken: exchange.codeToken, revision: pendingRevision, expires: pendingExpires),
            .sendFrame(exchangeID: exchange.id, frameBytes: confirmRBytes, wait: wait),
        ]
    }

    private mutating func processPairDone(
        exchange: ActiveExchange,
        pendingRevision: UUID,
        pendingExpires: Date,
        schedule: PairingKeySchedule,
        frame: WireFrame,
        wallNow: Date
    ) -> [PairingResponderAction] {
        // Terminal step for this exchange regardless of outcome.
        activeExchange = nil

        let pairDone: PairDoneMessage
        do {
            pairDone = try PairDoneMessage.decode(frame)
        } catch {
            return [.closeExchange(exchangeID: exchange.id, failure: .malformed)]
        }

        guard schedule.verifyTagKI(pairDone.tagKI) else {
            return [.closeExchange(exchangeID: exchange.id, failure: .badTag)]
        }

        do {
            let loaded = try store.load()
            if loaded.pending == nil && wallNow >= pendingExpires {
                return [.closeExchange(exchangeID: exchange.id, failure: .expired)]
            }
            let priorActiveRevisions = loaded.active.map(\.revision)
            let promoted = try store.promote(pendingRevision: pendingRevision, now: wallNow)
            return [
                .promoted(revision: promoted.revision, invalidatedRevisions: priorActiveRevisions),
            ]
        } catch PairingStoreError.pendingExpired {
            return [.closeExchange(exchangeID: exchange.id, failure: .expired)]
        } catch PairingStoreError.pendingRevisionMismatch {
            return [.closeExchange(exchangeID: exchange.id, failure: .cancelled)]
        } catch {
            // Failed read or write leaves both active and pending intact.
            return [.closeExchange(exchangeID: exchange.id, failure: .storageFailed)]
        }
    }

    private mutating func recordFailure(source: String, codeToken: UInt64) -> [PairingResponderAction] {
        guard var code = activeCode, code.token == codeToken else {
            return []
        }
        code.failuresBySource[source, default: 0] += 1
        code.totalFailures += 1
        if code.totalFailures >= Timing.maxPairingFailuresTotal {
            activeCode = nil
            return [.codeVoided(codeToken: codeToken)]
        }
        activeCode = code
        return []
    }

    private mutating func expireCurrentCode() -> [PairingResponderAction] {
        guard let code = activeCode else { return [] }
        let expiredToken = code.token
        activeCode = nil
        var actions: [PairingResponderAction] = [.codeExpired(codeToken: expiredToken)]
        if let exchange = activeExchange, exchange.codeToken == expiredToken {
            switch exchange.phase {
            case .awaitingPairConfirmI:
                activeExchange = nil
                actions.append(.closeExchange(exchangeID: exchange.id, failure: .expired))
            case .awaitingPairDone:
                // Already consumed before expiry.
                break
            }
        }
        return actions
    }

    private mutating func nextWait(nowMs: UInt64) -> FrameWait {
        let token = nextWaitToken
        nextWaitToken += 1
        return FrameWait(token: token, deadlineMs: nowMs &+ Timing.frameWaitTimeoutMs)
    }

    private func makeRejectAction(exchangeID: UUID, reason: PairRejectReason) -> PairingResponderAction {
        let bytes = (try? PairRejectMessage(reason: reason).encodeFrame()) ?? Data()
        return .sendRejectAndClose(exchangeID: exchangeID, reason: reason, frameBytes: bytes)
    }
}
