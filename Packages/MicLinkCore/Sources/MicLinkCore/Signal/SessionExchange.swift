// SPDX-License-Identifier: MIT

import Foundation

// MARK: - Frame Wait Specification

public struct FrameWait: Equatable, Sendable {
    public let token: UInt64
    public let deadlineMs: UInt64

    public init(token: UInt64, deadlineMs: UInt64) {
        self.token = token
        self.deadlineMs = deadlineMs
    }
}

// MARK: - Single-Use Challenge Registry

public enum ChallengeRegistryError: Error, Equatable, Sendable {
    case duplicateChallenge
    case randomFailure
}

/// Tracks fresh single-use 16-byte server challenges (`S`) across responder exchanges.
public final class ChallengeRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var issued: Set<Data> = []
    private var active: Set<Data> = []
    private let maxTrackedIssued: Int

    public init(maxTrackedIssued: Int = 4_096) {
        self.maxTrackedIssued = max(1, maxTrackedIssued)
    }

    public func issue(using random: any RandomSource) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        for _ in 0..<8 {
            let candidate: Data
            do {
                candidate = try random.bytes(count: Timing.nonceBytes)
            } catch {
                throw ChallengeRegistryError.randomFailure
            }
            guard candidate.count == Timing.nonceBytes else {
                throw ChallengeRegistryError.randomFailure
            }
            if !active.contains(candidate) && !issued.contains(candidate) {
                if issued.count >= maxTrackedIssued {
                    issued = active
                }
                issued.insert(candidate)
                active.insert(candidate)
                return candidate
            }
        }
        throw ChallengeRegistryError.duplicateChallenge
    }

    @discardableResult
    public func consume(_ nonce: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return active.remove(nonce) != nil
    }
}

// MARK: - Session Initiator (Side I, Pure State, No Sockets)

public enum SessionInitiatorStartResult: Equatable, Sendable {
    case sendHello(frameBytes: Data, wait: FrameWait)
}

public enum SessionInitiatorChallengeResult: Equatable, Sendable {
    case readyForOffer
    case failed(SignalFailure)
}

public enum SessionInitiatorOfferResult: Equatable, Sendable {
    case sendOffer(frameBytes: Data, wait: FrameWait)
    case failed(SignalFailure)
}

public enum SessionInitiatorReplyResult: Equatable, Sendable {
    case answer(session: UUID, sdp: Data, revision: UUID)
    case failed(SignalFailure)
}

public struct SessionInitiator: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Phase: Equatable, Sendable {
        case initial
        case awaitingChallenge
        case readyForOffer
        case awaitingReply
        case completed
        case failed(SignalFailure)
    }

    public let localID: DeviceID
    public let pinnedPeer: PeerRecord
    private let random: any RandomSource

    public private(set) var phase: Phase = .initial
    public private(set) var activeWait: FrameWait?
    private var nextWaitToken: UInt64 = 1

    private var clientNonce: Data?
    private var serverNonce: Data?
    private var sessionID: UUID?
    private var offerBodyHash: Data?

    public var description: String {
        "SessionInitiator(phase: \(phase), revision: \(pinnedPeer.revision.uuidString))"
    }

    public var debugDescription: String { description }

    public init(
        localID: DeviceID,
        pinnedPeer: PeerRecord,
        random: any RandomSource = SystemRandomSource()
    ) {
        self.localID = localID
        self.pinnedPeer = pinnedPeer
        self.random = random
    }

    public mutating func start(nowMs: UInt64) throws -> SessionInitiatorStartResult {
        guard phase == .initial else {
            throw SignalFailure.malformed
        }
        let nonce = try random.bytes(count: Timing.nonceBytes)
        let hello = try HelloMessage(idI: localID, clientNonce: nonce)
        let frameBytes = try hello.encodeFrame()
        self.clientNonce = nonce
        self.phase = .awaitingChallenge
        let wait = armWait(nowMs: nowMs)
        return .sendHello(frameBytes: frameBytes, wait: wait)
    }

    public mutating func receiveChallenge(rawFrame: Data, nowMs: UInt64) -> SessionInitiatorChallengeResult {
        guard let frame = try? FrameCodec.decodeSingle(rawFrame) else {
            return fail(.malformed)
        }
        return receiveChallenge(frame, nowMs: nowMs)
    }

    public mutating func receiveChallenge(_ frame: WireFrame, nowMs: UInt64) -> SessionInitiatorChallengeResult {
        guard phase == .awaitingChallenge else {
            return fail(.malformed)
        }
        if let wait = activeWait, nowMs >= wait.deadlineMs {
            return fail(.timeout)
        }
        activeWait = nil

        if frame.rawType == FrameType.rejectPlain.rawValue {
            guard let plain = try? RejectPlainMessage.decode(frame) else {
                return fail(.malformed)
            }
            return fail(plain.reason.signalFailure)
        }

        guard let challenge = try? ChallengeMessage.decode(frame) else {
            return fail(.malformed)
        }
        // I pins idR and local revision through the exchange.
        guard challenge.idR == pinnedPeer.id else {
            return fail(.malformed)
        }

        self.serverNonce = challenge.serverNonce
        self.phase = .readyForOffer
        return .readyForOffer
    }

    public mutating func buildOffer(session: UUID, sdp: Data, nowMs: UInt64) -> SessionInitiatorOfferResult {
        guard phase == .readyForOffer,
              let clientNonce,
              let serverNonce else {
            return failOffer(.malformed)
        }
        guard let msg = try? AuthenticatedSDPMessage(session: session, sdp: sdp),
              let bodyWithoutTag = try? msg.encodeBodyWithoutTag(),
              let keys = try? SessionKeys(pairingKey: pinnedPeer.key),
              let tag = try? keys.offerTag(
                  idI: localID,
                  idR: pinnedPeer.id,
                  clientNonce: clientNonce,
                  serverNonce: serverNonce,
                  bodyWithoutTag: bodyWithoutTag
              ) else {
            return failOffer(.malformed)
        }

        var fullBody = Data(capacity: bodyWithoutTag.count + tag.count)
        fullBody.append(bodyWithoutTag)
        fullBody.append(tag)

        guard let frameBytes = try? FrameCodec.encode(type: .offer, body: fullBody) else {
            return failOffer(.malformed)
        }

        self.sessionID = session
        self.offerBodyHash = WireCrypto.sha256(fullBody)
        self.phase = .awaitingReply
        let wait = armWait(nowMs: nowMs)
        return .sendOffer(frameBytes: frameBytes, wait: wait)
    }

    public mutating func receiveReply(rawFrame: Data, nowMs: UInt64) -> SessionInitiatorReplyResult {
        guard let frame = try? FrameCodec.decodeSingle(rawFrame) else {
            return failReply(.malformed)
        }
        return receiveReply(frame, nowMs: nowMs)
    }

    public mutating func receiveReply(_ frame: WireFrame, nowMs: UInt64) -> SessionInitiatorReplyResult {
        guard phase == .awaitingReply,
              let clientNonce,
              let serverNonce,
              let expectedSession = sessionID,
              let offerBodyHash else {
            return failReply(.malformed)
        }
        if let wait = activeWait, nowMs >= wait.deadlineMs {
            return failReply(.timeout)
        }
        activeWait = nil

        if frame.rawType == FrameType.rejectPlain.rawValue {
            guard let plain = try? RejectPlainMessage.decode(frame) else {
                return failReply(.malformed)
            }
            return failReply(plain.reason.signalFailure)
        }

        guard let keys = try? SessionKeys(pairingKey: pinnedPeer.key) else {
            return failReply(.internalError)
        }

        if frame.rawType == FrameType.answer.rawValue {
            guard let (bodyWithoutTag, tag) = try? AuthenticatedSDPMessage.splitTaggedBody(frame.body) else {
                return failReply(.malformed)
            }
            // Verify tag in constant time over original bytes before SDP parsing.
            guard keys.verifyReplyTag(
                tag,
                frameType: .answer,
                idI: localID,
                idR: pinnedPeer.id,
                clientNonce: clientNonce,
                serverNonce: serverNonce,
                offerBodyHash: offerBodyHash,
                bodyWithoutTag: bodyWithoutTag
            ) else {
                return failReply(.badTag)
            }
            guard let parsed = try? AuthenticatedSDPMessage.parseBodyWithoutTag(bodyWithoutTag),
                  parsed.session == expectedSession else {
                return failReply(.malformed)
            }
            self.phase = .completed
            return .answer(session: parsed.session, sdp: parsed.sdp, revision: pinnedPeer.revision)
        }

        if frame.rawType == FrameType.reject.rawValue {
            guard let (bodyWithoutTag, tag) = try? AuthenticatedSDPMessage.splitTaggedBody(frame.body) else {
                return failReply(.malformed)
            }
            guard keys.verifyReplyTag(
                tag,
                frameType: .reject,
                idI: localID,
                idR: pinnedPeer.id,
                clientNonce: clientNonce,
                serverNonce: serverNonce,
                offerBodyHash: offerBodyHash,
                bodyWithoutTag: bodyWithoutTag
            ) else {
                return failReply(.badTag)
            }
            guard let parsed = try? AuthenticatedRejectMessage.parseBodyWithoutTag(bodyWithoutTag),
                  parsed.session == expectedSession else {
                return failReply(.malformed)
            }
            return failReply(parsed.reason.signalFailure)
        }

        return failReply(.malformed)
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

    private mutating func armWait(nowMs: UInt64) -> FrameWait {
        let token = nextWaitToken
        nextWaitToken += 1
        let wait = FrameWait(token: token, deadlineMs: nowMs &+ Timing.frameWaitTimeoutMs)
        activeWait = wait
        return wait
    }

    private mutating func fail(_ reason: SignalFailure) -> SessionInitiatorChallengeResult {
        activeWait = nil
        phase = .failed(reason)
        return .failed(reason)
    }

    private mutating func failOffer(_ reason: SignalFailure) -> SessionInitiatorOfferResult {
        activeWait = nil
        phase = .failed(reason)
        return .failed(reason)
    }

    private mutating func failReply(_ reason: SignalFailure) -> SessionInitiatorReplyResult {
        activeWait = nil
        phase = .failed(reason)
        return .failed(reason)
    }
}

// MARK: - Session Responder (Side R, Pure State, No Sockets)

public struct OfferAdmission: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let peer: DeviceID
    public let revision: UUID
    public let session: UUID
    public let sdp: Data
    public let promotedFromPending: Bool
    public let invalidatedRevisions: [UUID]

    public var description: String {
        "OfferAdmission(revision: \(revision.uuidString), session: \(session.uuidString), sdpBytes: \(sdp.count), promoted: \(promotedFromPending))"
    }

    public var debugDescription: String { description }
}

public enum SessionResponderHelloResult: Equatable, Sendable {
    case sendChallenge(frameBytes: Data, wait: FrameWait)
    case rejectPlain(reason: PlainRejectReason, frameBytes: Data)
    case close(SignalFailure)
}

public enum SessionResponderOfferResult: Equatable, Sendable {
    case admitted(OfferAdmission)
    case rejectPlain(reason: PlainRejectReason, frameBytes: Data)
    case close(SignalFailure)
}

public enum SessionResponderCommitResult: Equatable, Sendable {
    case sendAnswer(frameBytes: Data)
    case sendReject(reason: SessionRejectReason, frameBytes: Data)
    case rejectPlain(reason: PlainRejectReason, frameBytes: Data)
    case close(SignalFailure)
}

public struct SessionResponder: CustomStringConvertible, CustomDebugStringConvertible {
    public enum Phase: Equatable, Sendable {
        case initial
        case awaitingHello
        case awaitingOffer
        case awaitingCommit
        case closed
    }

    public let localID: DeviceID
    private let store: any PairingStore
    private let challenges: ChallengeRegistry
    private let random: any RandomSource

    public private(set) var phase: Phase = .initial
    public private(set) var activeWait: FrameWait?
    private var nextWaitToken: UInt64 = 1

    private var peerID: DeviceID?
    private var clientNonce: Data?
    private var serverNonce: Data?
    private var hasOutstandingChallenge: Bool = false
    private var snapshotRevisions: Set<UUID> = []

    private var matchedRecord: PeerRecord?
    private var sessionID: UUID?
    private var offerBodyHash: Data?

    public var description: String {
        "SessionResponder(phase: \(phase))"
    }

    public var debugDescription: String { description }

    public init(
        localID: DeviceID,
        store: any PairingStore,
        challenges: ChallengeRegistry = ChallengeRegistry(),
        random: any RandomSource = SystemRandomSource()
    ) {
        self.localID = localID
        self.store = store
        self.challenges = challenges
        self.random = random
    }

    public mutating func begin(nowMs: UInt64) -> FrameWait {
        precondition(phase == .initial)
        phase = .awaitingHello
        return armWait(nowMs: nowMs)
    }

    public mutating func receiveHello(
        rawFrame: Data,
        nowMs: UInt64,
        wallNow: Date
    ) -> SessionResponderHelloResult {
        guard let frame = try? FrameCodec.decodeSingle(rawFrame) else {
            return closeHello(.malformed)
        }
        return receiveHello(frame, nowMs: nowMs, wallNow: wallNow)
    }

    public mutating func receiveHello(
        _ frame: WireFrame,
        nowMs: UInt64,
        wallNow: Date
    ) -> SessionResponderHelloResult {
        guard phase == .awaitingHello else {
            return closeHello(.malformed)
        }
        if let wait = activeWait, nowMs >= wait.deadlineMs {
            return closeHello(.timeout)
        }
        activeWait = nil

        let hello: HelloMessage
        do {
            hello = try HelloMessage.decode(frame)
        } catch SessionMessageError.unsupportedVersion {
            return rejectPlainHello(.version)
        } catch {
            return closeHello(.malformed)
        }

        let loaded: (active: [PeerRecord], pending: PeerRecord?, expiry: Date?)
        do {
            loaded = try store.load()
        } catch {
            return closeHello(.internalError)
        }

        var eligible: Set<UUID> = []
        for record in loaded.active where record.id == hello.idI {
            eligible.insert(record.revision)
        }
        if let pending = loaded.pending,
           pending.id == hello.idI,
           let expiry = loaded.expiry,
           wallNow < expiry {
            eligible.insert(pending.revision)
        }

        guard !eligible.isEmpty else {
            return rejectPlainHello(.notRecognised)
        }

        guard let sNonce = try? challenges.issue(using: random) else {
            return closeHello(.internalError)
        }
        self.serverNonce = sNonce
        self.hasOutstandingChallenge = true
        guard let challenge = try? ChallengeMessage(idR: localID, serverNonce: sNonce),
              let frameBytes = try? challenge.encodeFrame() else {
            return closeHello(.internalError)
        }

        self.peerID = hello.idI
        self.clientNonce = hello.clientNonce
        self.snapshotRevisions = eligible
        self.phase = .awaitingOffer
        let wait = armWait(nowMs: nowMs)
        return .sendChallenge(frameBytes: frameBytes, wait: wait)
    }

    public mutating func receiveOffer(
        rawFrame: Data,
        nowMs: UInt64,
        wallNow: Date
    ) -> SessionResponderOfferResult {
        guard let frame = try? FrameCodec.decodeSingle(rawFrame) else {
            return closeOffer(.malformed)
        }
        return receiveOffer(frame, nowMs: nowMs, wallNow: wallNow)
    }

    public mutating func receiveOffer(
        _ frame: WireFrame,
        nowMs: UInt64,
        wallNow: Date
    ) -> SessionResponderOfferResult {
        guard phase == .awaitingOffer,
              let idI = peerID,
              let cNonce = clientNonce,
              let sNonce = serverNonce else {
            return closeOffer(.malformed)
        }
        if let wait = activeWait, nowMs >= wait.deadlineMs {
            return closeOffer(.timeout)
        }
        activeWait = nil

        // Fresh challenges are single use; consume immediately before authentication.
        guard hasOutstandingChallenge, challenges.consume(sNonce) else {
            return closeOffer(.malformed)
        }
        self.hasOutstandingChallenge = false
        self.serverNonce = sNonce // retained for reply tag calculation if admitted

        guard frame.rawType == FrameType.offer.rawValue,
              let (bodyWithoutTag, receivedTag) = try? AuthenticatedSDPMessage.splitTaggedBody(frame.body) else {
            return closeOffer(.malformed)
        }

        let loaded: (active: [PeerRecord], pending: PeerRecord?, expiry: Date?)
        do {
            loaded = try store.load()
        } catch {
            return closeOffer(.internalError)
        }

        struct Candidate {
            let record: PeerRecord
            let isPending: Bool
        }

        var surviving: [Candidate] = []
        for record in loaded.active where record.id == idI && snapshotRevisions.contains(record.revision) {
            surviving.append(Candidate(record: record, isPending: false))
        }
        if let pending = loaded.pending,
           pending.id == idI,
           snapshotRevisions.contains(pending.revision),
           let expiry = loaded.expiry,
           wallNow < expiry {
            surviving.append(Candidate(record: pending, isPending: true))
        }

        // No surviving matching key at Offer gets RejectPlain(1).
        guard !surviving.isEmpty else {
            return rejectPlainOffer(.notRecognised)
        }

        // Verify against all surviving eligible revisions (try both on same-ID replacement),
        // requiring exact constant-time verification over original bytes and exactly one match.
        var matches: [Candidate] = []
        for candidate in surviving {
            if let keys = try? SessionKeys(pairingKey: candidate.record.key),
               keys.verifyOfferTag(
                   receivedTag,
                   idI: idI,
                   idR: localID,
                   clientNonce: cNonce,
                   serverNonce: sNonce,
                   bodyWithoutTag: bodyWithoutTag
               ) {
                matches.append(candidate)
            }
        }

        // Close silently on bad authentication (0 matches or ambiguous >1 matches).
        guard matches.count == 1 else {
            return closeOffer(.badTag)
        }
        let matched = matches[0]

        // Validate Offer payload structure and strict UTF-8 SDP after tag authentication.
        guard let parsedOffer = try? AuthenticatedSDPMessage.parseBodyWithoutTag(bodyWithoutTag) else {
            return closeOffer(.malformed)
        }

        var promotedFromPending = false
        var invalidatedRevisions: [UUID] = []
        let committedRecord: PeerRecord

        if matched.isPending {
            let priorActiveRevisions = loaded.active.map(\.revision)
            do {
                committedRecord = try store.promote(pendingRevision: matched.record.revision, now: wallNow)
                promotedFromPending = true
                invalidatedRevisions = priorActiveRevisions
            } catch let storeError as PairingStoreError {
                switch storeError {
                case .pendingExpired, .pendingRevisionMismatch:
                    return rejectPlainOffer(.notRecognised)
                case .corruptedData, .invalidRecord, .storageFailure:
                    // Failed write leaves both intact and denies admission.
                    return closeOffer(.internalError)
                }
            } catch {
                return closeOffer(.internalError)
            }
        } else {
            // Active record confirmed still active at admission.
            committedRecord = matched.record
        }

        self.matchedRecord = committedRecord
        self.sessionID = parsedOffer.session
        self.offerBodyHash = WireCrypto.sha256(frame.body)
        self.phase = .awaitingCommit

        return .admitted(
            OfferAdmission(
                peer: idI,
                revision: committedRecord.revision,
                session: parsedOffer.session,
                sdp: parsedOffer.sdp,
                promotedFromPending: promotedFromPending,
                invalidatedRevisions: invalidatedRevisions
            )
        )
    }

    public mutating func commitAnswer(sdp: Data) -> SessionResponderCommitResult {
        guard phase == .awaitingCommit,
              let record = matchedRecord,
              let idI = peerID,
              let cNonce = clientNonce,
              let sNonce = serverNonce,
              let session = sessionID,
              let offerHash = offerBodyHash else {
            return closeCommit(.malformed)
        }
        defer { terminateToClosed() }

        // Recheck matched revision in store at answer commit (catches revoke or replacement during answer).
        let activeCheck = recheckActiveRevision(record.revision)
        switch activeCheck {
        case .valid:
            break
        case .staleOrRevoked:
            return rejectPlainCommit(.notRecognised)
        case .storageFailed:
            return closeCommit(.internalError)
        }

        guard let msg = try? AuthenticatedSDPMessage(session: session, sdp: sdp),
              let bodyWithoutTag = try? msg.encodeBodyWithoutTag(),
              let keys = try? SessionKeys(pairingKey: record.key),
              let tag = try? keys.replyTag(
                  frameType: .answer,
                  idI: idI,
                  idR: localID,
                  clientNonce: cNonce,
                  serverNonce: sNonce,
                  offerBodyHash: offerHash,
                  bodyWithoutTag: bodyWithoutTag
              ) else {
            return closeCommit(.malformed)
        }

        var fullBody = Data(capacity: bodyWithoutTag.count + tag.count)
        fullBody.append(bodyWithoutTag)
        fullBody.append(tag)

        guard let frameBytes = try? FrameCodec.encode(type: .answer, body: fullBody) else {
            return closeCommit(.malformed)
        }
        return .sendAnswer(frameBytes: frameBytes)
    }

    public mutating func commitReject(reason: SessionRejectReason) -> SessionResponderCommitResult {
        guard phase == .awaitingCommit,
              let record = matchedRecord,
              let idI = peerID,
              let cNonce = clientNonce,
              let sNonce = serverNonce,
              let session = sessionID,
              let offerHash = offerBodyHash else {
            return closeCommit(.malformed)
        }
        defer { terminateToClosed() }

        // Recheck matched revision before signing Reject with that key.
        let activeCheck = recheckActiveRevision(record.revision)
        switch activeCheck {
        case .valid:
            break
        case .staleOrRevoked:
            return rejectPlainCommit(.notRecognised)
        case .storageFailed:
            return closeCommit(.internalError)
        }

        guard let msg = try? AuthenticatedRejectMessage(session: session, reason: reason),
              let bodyWithoutTag = try? msg.encodeBodyWithoutTag(),
              let keys = try? SessionKeys(pairingKey: record.key),
              let tag = try? keys.replyTag(
                  frameType: .reject,
                  idI: idI,
                  idR: localID,
                  clientNonce: cNonce,
                  serverNonce: sNonce,
                  offerBodyHash: offerHash,
                  bodyWithoutTag: bodyWithoutTag
              ) else {
            return closeCommit(.malformed)
        }

        var fullBody = Data(capacity: bodyWithoutTag.count + tag.count)
        fullBody.append(bodyWithoutTag)
        fullBody.append(tag)

        guard let frameBytes = try? FrameCodec.encode(type: .reject, body: fullBody) else {
            return closeCommit(.malformed)
        }
        return .sendReject(reason: reason, frameBytes: frameBytes)
    }

    public mutating func commitPlainReject(reason: PlainRejectReason) -> SessionResponderCommitResult {
        guard phase != .closed && phase != .initial else {
            return closeCommit(.malformed)
        }
        return rejectPlainCommit(reason)
    }

    @discardableResult
    public mutating func handleWaitTimeout(token: UInt64, nowMs: UInt64) -> Bool {
        guard let wait = activeWait,
              wait.token == token,
              nowMs >= wait.deadlineMs else {
            return false
        }
        terminateToClosed()
        return true
    }

    public mutating func close() {
        terminateToClosed()
    }

    private enum RevisionCheck {
        case valid
        case staleOrRevoked
        case storageFailed
    }

    private func recheckActiveRevision(_ revision: UUID) -> RevisionCheck {
        do {
            let loaded = try store.load()
            if loaded.active.contains(where: { $0.revision == revision }) {
                return .valid
            }
            return .staleOrRevoked
        } catch {
            return .storageFailed
        }
    }

    private mutating func terminateToClosed() {
        if hasOutstandingChallenge, let sNonce = serverNonce {
            _ = challenges.consume(sNonce)
            hasOutstandingChallenge = false
        }
        activeWait = nil
        phase = .closed
    }

    private mutating func armWait(nowMs: UInt64) -> FrameWait {
        let token = nextWaitToken
        nextWaitToken += 1
        let wait = FrameWait(token: token, deadlineMs: nowMs &+ Timing.frameWaitTimeoutMs)
        activeWait = wait
        return wait
    }

    private mutating func closeHello(_ failure: SignalFailure) -> SessionResponderHelloResult {
        terminateToClosed()
        return .close(failure)
    }

    private mutating func rejectPlainHello(_ reason: PlainRejectReason) -> SessionResponderHelloResult {
        terminateToClosed()
        let frameBytes = (try? RejectPlainMessage(reason: reason).encodeFrame()) ?? Data()
        return .rejectPlain(reason: reason, frameBytes: frameBytes)
    }

    private mutating func closeOffer(_ failure: SignalFailure) -> SessionResponderOfferResult {
        terminateToClosed()
        return .close(failure)
    }

    private mutating func rejectPlainOffer(_ reason: PlainRejectReason) -> SessionResponderOfferResult {
        terminateToClosed()
        let frameBytes = (try? RejectPlainMessage(reason: reason).encodeFrame()) ?? Data()
        return .rejectPlain(reason: reason, frameBytes: frameBytes)
    }

    private mutating func closeCommit(_ failure: SignalFailure) -> SessionResponderCommitResult {
        terminateToClosed()
        return .close(failure)
    }

    private mutating func rejectPlainCommit(_ reason: PlainRejectReason) -> SessionResponderCommitResult {
        terminateToClosed()
        let frameBytes = (try? RejectPlainMessage(reason: reason).encodeFrame()) ?? Data()
        return .rejectPlain(reason: reason, frameBytes: frameBytes)
    }
}
