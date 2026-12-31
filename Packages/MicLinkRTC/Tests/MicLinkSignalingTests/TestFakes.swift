// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
@testable import MicLinkSignaling
import os

/// True when `SKYMIC_SLOW_MACHINE=1` is set (shared CI runners / loaded machines).
internal var isSlowMachine: Bool {
    ProcessInfo.processInfo.environment["SKYMIC_SLOW_MACHINE"] == "1"
}

// MARK: - Thread-safe test recorder

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }

    func withLockIfAvailable<R>(_ body: (inout Value) -> R) -> R? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return body(&storage)
    }

    func withLockHeldForTesting(_ body: @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body()
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Race-free pause gate for deterministic tests: registers the pause continuation under the same
/// lock that signals entry, and immediately resumes if `release()` raced ahead of `pause()`.
final class TestPauseGate: @unchecked Sendable {
    private struct State {
        var entered = false
        var released = false
        var enterWaiters: [CheckedContinuation<Void, Never>] = []
        var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = LockedBox(State())

    var isEntered: Bool { state.withLock { $0.entered } }

    func pause(onEntered: (@Sendable () -> Void)? = nil) async {
        await withCheckedContinuation { cont in
            let (enterWaiters, resumeNow) = state.withLock { s -> ([CheckedContinuation<Void, Never>], Bool) in
                s.entered = true
                let ew = s.enterWaiters
                s.enterWaiters.removeAll()
                if s.released {
                    return (ew, true)
                }
                s.pauseWaiters.append(cont)
                return (ew, false)
            }
            for w in enterWaiters { w.resume() }
            onEntered?()
            if resumeNow {
                cont.resume()
            }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { cont in
            let already = state.withLock { s -> Bool in
                if s.entered { return true }
                s.enterWaiters.append(cont)
                return false
            }
            if already {
                cont.resume()
            }
        }
    }

    func release() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.released = true
            let pw = s.pauseWaiters
            s.pauseWaiters.removeAll()
            return pw
        }
        for w in waiters { w.resume() }
    }
}

// MARK: - Injectable Identity & Interface Providers

actor StubIdentityProvider: TailscaleIdentityProvider {
    private var responses: [Result<TailscaleIdentity, Error>]
    private var defaultResponse: Result<TailscaleIdentity, Error>
    private(set) var callCount: Int = 0

    init(
        defaultResponse: Result<TailscaleIdentity, Error>,
        queuedResponses: [Result<TailscaleIdentity, Error>] = []
    ) {
        self.defaultResponse = defaultResponse
        self.responses = queuedResponses
    }

    func setDefault(_ response: Result<TailscaleIdentity, Error>) {
        self.defaultResponse = response
    }

    func enqueue(_ response: Result<TailscaleIdentity, Error>) {
        responses.append(response)
    }

    func currentIdentity() async throws -> TailscaleIdentity {
        callCount += 1
        let next = responses.isEmpty ? defaultResponse : responses.removeFirst()
        return try next.get()
    }
}

actor SequencedIdentityProvider: TailscaleIdentityProvider {
    typealias Handler = @Sendable (Int) async throws -> TailscaleIdentity
    private let handler: Handler
    private(set) var callCount: Int = 0

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func currentIdentity() async throws -> TailscaleIdentity {
        callCount += 1
        let n = callCount
        return try await handler(n)
    }
}

final class StubInterfaceProvider: LocalInterfaceProvider, @unchecked Sendable {
    private let box: LockedBox<[LocalInterfaceAddress]>

    init(_ interfaces: [LocalInterfaceAddress]) {
        self.box = LockedBox(interfaces)
    }

    func setInterfaces(_ interfaces: [LocalInterfaceAddress]) {
        box.withLock { $0 = interfaces }
    }

    func ipv4Interfaces() -> [LocalInterfaceAddress] {
        box.value
    }
}

// MARK: - Fake MicLinkCore Codec Implementations (Session + Pairing)

/// Minimal deterministic fake server codec matching wire-protocol frame types and sequence rules.
/// Real MicLinkCore (`MicLinkCore` Pairing/Signal) replaces this with X25519/HKDF/HMAC-SHA256 verification.
final class FakeServerCodec: SignalingServerCodec, @unchecked Sendable {
    enum HelloBehavior: Sendable {
        case challenge
        case rejectPlain(UInt8)
        case closeSilently
    }

    enum OfferBehavior: Sendable {
        case admit
        case rejectPlain(UInt8)
        case closeSilently
        case delayThenAdmit(ms: UInt64)
    }

    enum PairingBehavior: Sendable {
        case succeed
        case rejectAtInit(UInt8)
        case rejectAtConfirm(UInt8)
    }

    let deviceID: DeviceID
    let revision: UUID
    let helloBehavior: LockedBox<HelloBehavior>
    let offerBehavior: LockedBox<OfferBehavior>
    let pairingBehavior: LockedBox<PairingBehavior>

    let abortedReasons = LockedBox<[SignalFailure]>([])
    let timedOutWaitTokens = LockedBox<[UInt64]>([])
    let completedPairings = LockedBox<Int>(0)
    let seenBoundaries = LockedBox<[LinkBoundary]>([])
    let offerAuthHook = LockedBox<(@Sendable () async -> Void)?>(nil)
    let encodeReplyHook = LockedBox<(@Sendable () async -> Void)?>(nil)
    let clock: any SignalingClock
    let waitTimeoutOverrideMs: UInt64

    init(
        deviceID: DeviceID = DeviceID(bytes: Array(0x40...0x4F))!,
        revision: UUID = UUID(),
        helloBehavior: HelloBehavior = .challenge,
        offerBehavior: OfferBehavior = .admit,
        pairingBehavior: PairingBehavior = .succeed,
        clock: any SignalingClock = ContinuousSignalingClock(),
        waitTimeoutOverrideMs: UInt64 = Timing.frameWaitTimeoutMs
    ) {
        self.deviceID = deviceID
        self.revision = revision
        self.helloBehavior = LockedBox(helloBehavior)
        self.offerBehavior = LockedBox(offerBehavior)
        self.pairingBehavior = LockedBox(pairingBehavior)
        self.clock = clock
        self.waitTimeoutOverrideMs = waitTimeoutOverrideMs
    }

    func makeExchange(
        connectionID: UUID,
        boundary: LinkBoundary,
        firstFrameType: UInt8,
        closeConnection: @escaping @Sendable () -> Void
    ) async -> (any ServerSignalingExchange)? {
        seenBoundaries.withLock { $0.append(boundary) }
        if firstFrameType == FrameType.hello.rawValue {
            return FakeServerSessionExchange(parent: self)
        } else if firstFrameType == FrameType.pairInit.rawValue {
            return FakeServerPairingExchange(parent: self)
        }
        return nil
    }
}

private final class FakeServerSessionExchange: ServerSignalingExchange, @unchecked Sendable {
    private let parent: FakeServerCodec
    private let state = LockedBox<(step: Int, session: UUID?, nextToken: UInt64)>((0, nil, 1))

    init(parent: FakeServerCodec) {
        self.parent = parent
    }

    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
        let (step, nextTok) = state.withLock { s -> (Int, UInt64) in
            let current = s.step
            s.step += 1
            let tok = s.nextToken
            s.nextToken += 1
            return (current, tok)
        }

        if step == 0 {
            // Expect Hello (0x10): version(1) | idI(16) | C(16) = 33 bytes
            guard frame.rawType == FrameType.hello.rawValue,
                  frame.body.count == 33,
                  frame.body.first == 0x01
            else {
                if frame.rawType == FrameType.hello.rawValue,
                   !frame.body.isEmpty,
                   frame.body.first != 0x01
                {
                    return .sendAndClose(WireFrame(type: .rejectPlain, body: Data([2])))
                }
                return .close
            }

            switch parent.helloBehavior.value {
            case .challenge:
                // Challenge (0x11): idR(16) | S(16)
                var body = Data(repeating: 0x50, count: 16)
                body.append(Data(repeating: 0x90, count: 16))
                let wait = FrameWait(
                    token: nextTok,
                    deadlineMs: parent.clock.nowMs() &+ parent.waitTimeoutOverrideMs
                )
                return .sendAndContinue(WireFrame(type: .challenge, body: body), wait: wait)
            case .rejectPlain(let reason):
                return .sendAndClose(WireFrame(type: .rejectPlain, body: Data([reason])))
            case .closeSilently:
                return .close
            }
        } else if step == 1 {
            // Expect Offer (0x12): session(16) | u16(sdpLen) | sdp | tag(32)
            guard frame.rawType == FrameType.offer.rawValue,
                  frame.body.count >= 16 + 2 + 1 + 32
            else {
                return .close
            }

            let sessionBytes = Array(frame.body.prefix(16))
            let session = uuidFromBytes(sessionBytes)
            let sdpLen = Int(frame.body[16]) << 8 | Int(frame.body[17])
            guard sdpLen >= 1, frame.body.count == 16 + 2 + sdpLen + 32 else {
                return .close
            }
            let sdp = Data(frame.body[18..<(18 + sdpLen)])
            let tag = Data(frame.body[(18 + sdpLen)...])
            // Fake tag check: all 0xAA means valid, anything else fails silently.
            guard tag == Data(repeating: 0xAA, count: 32) else {
                return .close
            }

            state.withLock { $0.session = session }
            if let hook = parent.offerAuthHook.value {
                await hook()
            }

            switch parent.offerBehavior.value {
            case .admit:
                return .holdOffer(
                    VerifiedOffer(peer: parent.deviceID, revision: parent.revision, session: session, sdp: sdp)
                )
            case .delayThenAdmit(let ms):
                try? await Task.sleep(for: .milliseconds(Int64(ms)))
                return .holdOffer(
                    VerifiedOffer(peer: parent.deviceID, revision: parent.revision, session: session, sdp: sdp)
                )
            case .rejectPlain(let reason):
                return .sendAndClose(WireFrame(type: .rejectPlain, body: Data([reason])))
            case .closeSilently:
                return .close
            }
        }

        return .close
    }

    func encodeReply(_ reply: Reply) async -> EncodedServerReply {
        if let hook = parent.encodeReplyHook.value {
            await hook()
        }
        guard let session = state.value.session else {
            return EncodedServerReply(frame: nil, commitFailure: .internalError)
        }
        let sessionData = bytesFromUUID(session)
        let fakeTag = Data(repeating: 0xBB, count: 32)

        switch reply {
        case .answer(let sdp):
            guard sdp.count >= Timing.minSDPBytes, sdp.count <= Timing.maxSDPBytes else {
                return EncodedServerReply(frame: nil, commitFailure: .malformed)
            }
            var body = Data(capacity: 16 + 2 + sdp.count + 32)
            body.append(sessionData)
            body.append(UInt8((sdp.count >> 8) & 0xFF))
            body.append(UInt8(sdp.count & 0xFF))
            body.append(sdp)
            body.append(fakeTag)
            return EncodedServerReply(frame: WireFrame(type: .answer, body: body), commitFailure: nil)

        case .busy:
            return encodeSignedReject(sessionData: sessionData, reason: 4, tag: fakeTag)
        case .noCandidate:
            return encodeSignedReject(sessionData: sessionData, reason: 7, tag: fakeTag)
        case .internalError:
            return encodeSignedReject(sessionData: sessionData, reason: 8, tag: fakeTag)
        case .notRecognised:
            return EncodedServerReply(frame: WireFrame(type: .rejectPlain, body: Data([1])), commitFailure: nil)
        case .close:
            return EncodedServerReply(frame: nil, commitFailure: nil)
        }
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        parent.timedOutWaitTokens.withLock { $0.append(waitToken) }
        parent.abortedReasons.withLock { $0.append(.timeout) }
    }

    func abort(waitToken: UInt64?, reason: SignalFailure) async {
        parent.abortedReasons.withLock { $0.append(reason) }
    }

    private func encodeSignedReject(sessionData: Data, reason: UInt8, tag: Data) -> EncodedServerReply {
        var body = Data(capacity: 16 + 1 + 32)
        body.append(sessionData)
        body.append(reason)
        body.append(tag)
        return EncodedServerReply(frame: WireFrame(type: .reject, body: body), commitFailure: nil)
    }
}

private final class FakeServerPairingExchange: ServerSignalingExchange, @unchecked Sendable {
    private let parent: FakeServerCodec
    private let state = LockedBox<(step: Int, nextToken: UInt64)>((0, 1))

    init(parent: FakeServerCodec) {
        self.parent = parent
    }

    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
        let (current, tok) = state.withLock { s -> (Int, UInt64) in
            let v = s.step
            s.step += 1
            let t = s.nextToken
            s.nextToken += 1
            return (v, t)
        }

        switch current {
        case 0:
            guard frame.rawType == FrameType.pairInit.rawValue, frame.body.first == 0x01 else {
                return .close
            }
            if case .rejectAtInit(let reason) = parent.pairingBehavior.value {
                return .sendAndClose(WireFrame(type: .pairReject, body: Data([reason])))
            }
            let wait = FrameWait(token: tok, deadlineMs: parent.clock.nowMs() &+ parent.waitTimeoutOverrideMs)
            return .sendAndContinue(WireFrame(type: .pairResp, body: Data(repeating: 0x22, count: 64)), wait: wait)

        case 1:
            guard frame.rawType == FrameType.pairConfirmI.rawValue, frame.body.count == 32 else {
                return .close
            }
            if case .rejectAtConfirm(let reason) = parent.pairingBehavior.value {
                return .sendAndClose(WireFrame(type: .pairReject, body: Data([reason])))
            }
            let wait = FrameWait(token: tok, deadlineMs: parent.clock.nowMs() &+ parent.waitTimeoutOverrideMs)
            return .sendAndContinue(WireFrame(type: .pairConfirmR, body: Data(repeating: 0x44, count: 64)), wait: wait)

        case 2:
            guard frame.rawType == FrameType.pairDone.rawValue, frame.body.count == 32 else {
                return .close
            }
            parent.completedPairings.withLock { $0 += 1 }
            return .close

        default:
            return .close
        }
    }

    func encodeReply(_ reply: Reply) async -> EncodedServerReply {
        EncodedServerReply(frame: nil, commitFailure: .malformed)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        parent.timedOutWaitTokens.withLock { $0.append(waitToken) }
        parent.abortedReasons.withLock { $0.append(.timeout) }
    }

    func abort(waitToken: UInt64?, reason: SignalFailure) async {
        parent.abortedReasons.withLock { $0.append(reason) }
    }
}

final class FakeClientSessionCodec: SignalingClientSessionCodec, @unchecked Sendable {
    let deviceID: DeviceID
    let offerTagByte: UInt8
    let clock: any SignalingClock
    let waitTimeoutOverrideMs: UInt64
    let verifyChallengeHook = LockedBox<(@Sendable () async -> Void)?>(nil)
    let encodeOfferHook = LockedBox<(@Sendable () async -> Void)?>(nil)
    let verifyOfferReplyHook = LockedBox<(@Sendable () async -> Void)?>(nil)
    let timedOutWaitTokens = LockedBox<[UInt64]>([])
    private let expectedSession = LockedBox<UUID?>(nil)
    private let nextToken = LockedBox<UInt64>(1)

    init(
        deviceID: DeviceID = DeviceID(bytes: Array(0x40...0x4F))!,
        offerTagByte: UInt8 = 0xAA,
        clock: any SignalingClock = ContinuousSignalingClock(),
        waitTimeoutOverrideMs: UInt64 = Timing.frameWaitTimeoutMs
    ) {
        self.deviceID = deviceID
        self.offerTagByte = offerTagByte
        self.clock = clock
        self.waitTimeoutOverrideMs = waitTimeoutOverrideMs
    }

    private func allocWait() -> FrameWait {
        let tok = nextToken.withLock { v -> UInt64 in
            let current = v
            v += 1
            return current
        }
        return FrameWait(token: tok, deadlineMs: clock.nowMs() &+ waitTimeoutOverrideMs)
    }

    func encodeHello() async -> Result<ClientOutboundFrame, SignalFailure> {
        var body = Data([0x01])
        body.append(contentsOf: deviceID.bytes)
        body.append(Data(repeating: 0x80, count: 16))
        return .success(ClientOutboundFrame(frame: WireFrame(type: .hello, body: body), wait: allocWait()))
    }

    func verifyChallenge(_ frame: WireFrame, waitToken: UInt64) async -> Result<Void, SignalFailure> {
        if let hook = verifyChallengeHook.value {
            await hook()
        }
        if frame.rawType == FrameType.rejectPlain.rawValue {
            return .failure(mapPlainReject(frame.body))
        }
        guard frame.rawType == FrameType.challenge.rawValue, frame.body.count == 32 else {
            return .failure(.malformed)
        }
        return .success(())
    }

    func encodeOffer(session: UUID, sdp: Data) async -> Result<ClientOutboundFrame, SignalFailure> {
        if let hook = encodeOfferHook.value {
            await hook()
        }
        guard sdp.count >= Timing.minSDPBytes, sdp.count <= Timing.maxSDPBytes else {
            return .failure(.malformed)
        }
        expectedSession.withLock { $0 = session }
        var body = Data(capacity: 16 + 2 + sdp.count + 32)
        body.append(bytesFromUUID(session))
        body.append(UInt8((sdp.count >> 8) & 0xFF))
        body.append(UInt8(sdp.count & 0xFF))
        body.append(sdp)
        body.append(Data(repeating: offerTagByte, count: 32))
        return .success(ClientOutboundFrame(frame: WireFrame(type: .offer, body: body), wait: allocWait()))
    }

    func verifyOfferReply(_ frame: WireFrame, waitToken: UInt64) async -> Result<Data, SignalFailure> {
        if let hook = verifyOfferReplyHook.value {
            await hook()
        }
        if frame.rawType == FrameType.rejectPlain.rawValue {
            return .failure(mapPlainReject(frame.body))
        }
        guard let expected = expectedSession.value else { return .failure(.internalError) }

        if frame.rawType == FrameType.reject.rawValue {
            guard frame.body.count == 16 + 1 + 32 else { return .failure(.malformed) }
            guard uuidFromBytes(Array(frame.body.prefix(16))) == expected else { return .failure(.malformed) }
            guard Data(frame.body.suffix(32)) == Data(repeating: 0xBB, count: 32) else { return .failure(.badTag) }
            switch frame.body[16] {
            case 4: return .failure(.busy)
            case 7: return .failure(.noCandidate)
            case 8: return .failure(.internalError)
            default: return .failure(.malformed)
            }
        }

        if frame.rawType == FrameType.answer.rawValue {
            guard frame.body.count >= 16 + 2 + 1 + 32 else { return .failure(.malformed) }
            guard uuidFromBytes(Array(frame.body.prefix(16))) == expected else { return .failure(.malformed) }
            let len = Int(frame.body[16]) << 8 | Int(frame.body[17])
            guard len >= 1, frame.body.count == 16 + 2 + len + 32 else { return .failure(.malformed) }
            guard Data(frame.body[(18 + len)...]) == Data(repeating: 0xBB, count: 32) else { return .failure(.badTag) }
            return .success(Data(frame.body[18..<(18 + len)]))
        }

        return .failure(.malformed)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        timedOutWaitTokens.withLock { $0.append(waitToken) }
    }

    private func mapPlainReject(_ body: Data) -> SignalFailure {
        guard body.count == 1 else { return .malformed }
        switch body[0] {
        case 1: return .notRecognised
        case 2: return .plainVersion
        case 4: return .plainBusy
        default: return .malformed
        }
    }
}

final class FakeClientPairingCodec: SignalingClientPairingCodec, @unchecked Sendable {
    let clock: any SignalingClock
    let waitTimeoutOverrideMs: UInt64
    let committedRevision: UUID
    let timedOutWaitTokens = LockedBox<[UInt64]>([])
    private let state = LockedBox<(step: Int, nextToken: UInt64)>((0, 1))

    init(
        clock: any SignalingClock = ContinuousSignalingClock(),
        waitTimeoutOverrideMs: UInt64 = Timing.frameWaitTimeoutMs,
        committedRevision: UUID = UUID()
    ) {
        self.clock = clock
        self.waitTimeoutOverrideMs = waitTimeoutOverrideMs
        self.committedRevision = committedRevision
    }

    private func allocWait() -> FrameWait {
        let tok = state.withLock { s -> UInt64 in
            let t = s.nextToken
            s.nextToken += 1
            return t
        }
        return FrameWait(token: tok, deadlineMs: clock.nowMs() &+ waitTimeoutOverrideMs)
    }

    func encodePairInit() async -> Result<ClientOutboundFrame, SignalFailure> {
        var body = Data([0x01])
        body.append(Data(repeating: 0x11, count: 64))
        return .success(ClientOutboundFrame(frame: WireFrame(type: .pairInit, body: body), wait: allocWait()))
    }

    func handleServerFrame(_ frame: WireFrame, waitToken: UInt64) async -> ClientPairingAction {
        if frame.rawType == FrameType.pairReject.rawValue {
            guard frame.body.count == 1, let reason = PairRejectReason(rawValue: frame.body[0]) else {
                return .failed(.malformed)
            }
            return .failed(.rejected(reason))
        }

        let current = state.withLock { s -> Int in
            let v = s.step
            s.step += 1
            return v
        }

        if current == 0 {
            guard frame.rawType == FrameType.pairResp.rawValue else { return .failed(.malformed) }
            return .sendAndContinue(WireFrame(type: .pairConfirmI, body: Data(repeating: 0x33, count: 32)), wait: allocWait())
        } else if current == 1 {
            guard frame.rawType == FrameType.pairConfirmR.rawValue else { return .failed(.malformed) }
            return .commitAndSendPairDone(
                revision: committedRevision,
                frame: WireFrame(type: .pairDone, body: Data(repeating: 0x55, count: 32))
            )
        }
        return .failed(.malformed)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        timedOutWaitTokens.withLock { $0.append(waitToken) }
    }
}

// MARK: - Mock Transport (for deterministic address-change rebind, limits, and boundary violation tests)

final class MockSignalingConnection: SignalingConnection, @unchecked Sendable {
    let connectionID: UUID
    let remoteIPv4Hint: String?

    private struct State {
        var closed = false
        var boundaryResult: Result<LinkBoundary, SignalFailure>
        var incomingFrames: [Result<WireFrame, SignalFailure>]
        var sentFrames: [(frame: WireFrame, isFinal: Bool)] = []
        var readTimeoutMsHistory: [UInt64] = []
        var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
        var readWaitToken: UInt64 = 0
        var watchHandler: (@Sendable (SignalFailure) -> Void)?
        var startWatchDelayMs: UInt64 = 0
        var startWatchImmediateFailure: SignalFailure?
        var finalTicketCheckFailure: SignalFailure?
        var writeDelayMs: UInt64 = 0
        var failWriteWith: SignalFailure?
        var failFinalWriteWith: SignalFailure?
    }

    private let state: LockedBox<State>

    var isClosedSnapshot: Bool { state.value.closed }
    var sentFrames: [(frame: WireFrame, isFinal: Bool)] { state.value.sentFrames }
    var readTimeoutMsHistory: [UInt64] { state.value.readTimeoutMsHistory }

    init(
        connectionID: UUID = UUID(),
        remoteIPv4Hint: String?,
        boundaryResult: Result<LinkBoundary, SignalFailure>,
        incomingFrames: [Result<WireFrame, SignalFailure>] = [],
        writeDelayMs: UInt64 = 0,
        failWriteWith: SignalFailure? = nil,
        failFinalWriteWith: SignalFailure? = nil
    ) {
        self.connectionID = connectionID
        self.remoteIPv4Hint = remoteIPv4Hint
        self.state = LockedBox(
            State(
                boundaryResult: boundaryResult,
                incomingFrames: incomingFrames,
                writeDelayMs: writeDelayMs,
                failWriteWith: failWriteWith,
                failFinalWriteWith: failFinalWriteWith
            )
        )
    }

    func pushIncoming(_ result: Result<WireFrame, SignalFailure>) {
        let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = state.withLock { s in
            if let cont = s.readWaiter {
                s.readWaiter = nil
                return cont
            }
            s.incomingFrames.append(result)
            return nil
        }
        waiter?.resume(returning: result)
    }

    /// Simulates a graceful TCP half-close (FIN) arriving on the receive path: only observed if
    /// the connection has armed a receive-based disconnect watch (mirrors real kernel TCP behavior).
    func simulatePeerHalfClose(_ reason: SignalFailure = .cancelled) {
        let watcher = state.withLock { s -> (@Sendable (SignalFailure) -> Void)? in
            let h = s.watchHandler
            if h != nil {
                s.closed = true
                s.watchHandler = nil
            }
            return h
        }
        watcher?(reason)
    }

    func simulatePeerDisconnect(_ reason: SignalFailure = .cancelled) {
        let (waiter, watcher) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            (@Sendable (SignalFailure) -> Void)?
        ) in
            s.closed = true
            let w = s.readWaiter
            s.readWaiter = nil
            let h = s.watchHandler
            s.watchHandler = nil
            return (w, h)
        }
        waiter?.resume(returning: .failure(reason))
        watcher?(reason)
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        let closed = state.value.closed
        if closed { return .failure(.cancelled) }
        return state.value.boundaryResult
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        switch await startAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider) {
        case .success(let boundary):
            return .connected(boundary)
        case .failure(.boundaryViolation):
            return .boundaryViolation
        case .failure(.cancelled):
            return .cancelled(connectStarted: false)
        case .failure(let err):
            return .transient(connectStarted: true, failure: err)
        }
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        if let immediate = state.withLock({ s -> Result<WireFrame, SignalFailure>? in
            s.readTimeoutMsHistory.append(timeoutMs)
            if s.closed { return .failure(.cancelled) }
            if !s.incomingFrames.isEmpty {
                return s.incomingFrames.removeFirst()
            }
            return nil
        }) {
            return immediate
        }

        // Suspend until pushed, closed, or timeout expires.
        // Register the continuation BEFORE starting the timeout task so a fast timeout under load
        // can never fire and exit before `readWaiter` is installed.
        let timeoutTaskBox = LockedBox<Task<Void, Never>?>(nil)
        defer { timeoutTaskBox.value?.cancel() }

        return await withCheckedContinuation { cont in
            let registered: (immediate: Result<WireFrame, SignalFailure>?, token: UInt64) = state.withLock { s in
                if s.closed { return (.failure(.cancelled), 0) }
                if !s.incomingFrames.isEmpty { return (s.incomingFrames.removeFirst(), 0) }
                s.readWaitToken &+= 1
                let tok = s.readWaitToken
                s.readWaiter = cont
                return (nil, tok)
            }
            if let alreadyResolved = registered.immediate {
                cont.resume(returning: alreadyResolved)
                return
            }
            let tok = registered.token
            let task = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int64(clamping: timeoutMs)))
                guard !Task.isCancelled, let self else { return }
                let waiter = self.state.withLock { s -> CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? in
                    guard s.readWaitToken == tok, let w = s.readWaiter else { return nil }
                    s.readWaiter = nil
                    s.closed = true
                    return w
                }
                waiter?.resume(returning: .failure(.timeout))
            }
            timeoutTaskBox.withLock { $0 = task }
        }
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let waiter = EnqueuedWriteWaiter()
        enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { waiter.resolve($0) }
        return await waiter.wait()
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        let (delayMs, failErr, failFinalErr) = state.withLock { s -> (UInt64, SignalFailure?, SignalFailure?) in
            s.watchHandler = nil
            return (s.writeDelayMs, s.failWriteWith, s.failFinalWriteWith)
        }
        if delayMs == 0 {
            let outcome: Result<Void, SignalFailure> = state.withLock { s in
                if s.closed { return .failure(.cancelled) }
                if let failErr { return .failure(failErr) }
                if isFinal, let failFinalErr { return .failure(failFinalErr) }
                s.sentFrames.append((frame, isFinal))
                return .success(())
            }
            completion(outcome)
            return
        }
        Task { [weak self] in
            let sleepMs = min(delayMs, timeoutMs)
            try? await Task.sleep(for: .milliseconds(Int64(sleepMs)))
            guard let self else {
                completion(.failure(.cancelled))
                return
            }
            if delayMs >= timeoutMs {
                self.close()
                completion(.failure(.timeout))
                return
            }
            let outcome: Result<Void, SignalFailure> = self.state.withLock { s in
                if s.closed { return .failure(.cancelled) }
                if let failErr { return .failure(failErr) }
                if isFinal, let failFinalErr { return .failure(failFinalErr) }
                s.sentFrames.append((frame, isFinal))
                return .success(())
            }
            completion(outcome)
        }
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        let (delayMs, immediateOverride) = state.withLock { s in
            (s.startWatchDelayMs, s.startWatchImmediateFailure)
        }
        if delayMs > 0 {
            try? await Task.sleep(for: .milliseconds(Int64(clamping: delayMs)))
        }
        return state.withLock { s in
            if s.closed { return .cancelled }
            if let immediateOverride {
                s.closed = true
                return immediateOverride
            }
            s.watchHandler = onEvent
            return nil
        }
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        state.withLock { s in
            if s.closed { return .cancelled }
            if let failure = s.finalTicketCheckFailure {
                s.closed = true
                return failure
            }
            return nil
        }
    }

    func configureWatchTestBehavior(
        startDelayMs: UInt64 = 0,
        startImmediateFailure: SignalFailure? = nil,
        finalTicketCheckFailure: SignalFailure? = nil
    ) {
        state.withLock { s in
            s.startWatchDelayMs = startDelayMs
            s.startWatchImmediateFailure = startImmediateFailure
            s.finalTicketCheckFailure = finalTicketCheckFailure
        }
    }

    func stopDisconnectWatch() {
        state.withLock { $0.watchHandler = nil }
    }

    func close() {
        let waiter = state.withLock { s -> CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? in
            s.closed = true
            s.watchHandler = nil
            let w = s.readWaiter
            s.readWaiter = nil
            return w
        }
        waiter?.resume(returning: .failure(.cancelled))
    }

    func closeAndWaitForDescriptorClosed() async {
        close()
    }
}

/// Bidirectional in-memory `SignalingConnection` pair connecting `SignalingClient` directly to
/// `SignalingListener` (simulates a real TCP stream with EOF, disconnect watch, and optional
/// fault injection such as dropping the final `PairDone` frame).
final class LoopbackConnectionPair: @unchecked Sendable {
    let client: LoopbackEndpointConnection
    let server: LoopbackEndpointConnection

    init(
        clientBoundary: LinkBoundary,
        serverBoundary: LinkBoundary,
        dropClientFinalWriteWith: SignalFailure? = nil,
        holdServerFinalWrite: Bool = false,
        clock: VirtualSignalingClock? = nil
    ) {
        let clientEnd = LoopbackEndpointConnection(
            remoteIPv4Hint: clientBoundary.remoteAddress,
            boundary: clientBoundary,
            failFinalWriteWith: dropClientFinalWriteWith,
            clock: clock
        )
        let serverEnd = LoopbackEndpointConnection(
            remoteIPv4Hint: serverBoundary.remoteAddress,
            boundary: serverBoundary,
            failFinalWriteWith: nil,
            holdFinalWrite: holdServerFinalWrite,
            clock: clock
        )
        clientEnd.attachPeer(serverEnd)
        serverEnd.attachPeer(clientEnd)
        self.client = clientEnd
        self.server = serverEnd
    }
}

final class LoopbackEndpointConnection: SignalingConnection, @unchecked Sendable {
    let connectionID: UUID
    let remoteIPv4Hint: String?
    private let boundary: LinkBoundary
    private let failFinalWriteWith: SignalFailure?
    private let holdFinalWrite: Bool
    private let virtualClock: VirtualSignalingClock?

    private struct State {
        weak var peer: LoopbackEndpointConnection?
        var closed = false
        var incoming: [WireFrame] = []
        var peerClosed = false
        var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
        var readWaitToken: UInt64 = 0
        var readVirtualTimerID: UInt64?
        var watchHandler: (@Sendable (SignalFailure) -> Void)?
        var sentFrames: [(frame: WireFrame, isFinal: Bool)] = []
        var sentRawWireFrames: [Data] = []
        var onEnqueueHook: (@Sendable (WireFrame) -> Void)?
        var finalWriteQueued = false
        var nextFinalWriteWaitToken: UInt64 = 0
        var finalWriteQueuedWaiter: (token: UInt64, cont: CheckedContinuation<Bool, Never>, timer: DispatchSourceTimer)?
        var heldFinalWrite: (frame: WireFrame, completion: @Sendable (Result<Void, SignalFailure>) -> Void)?
        var heldFinalWriteTimer: DispatchSourceTimer?
        var heldFinalWriteVirtualTimerID: UInt64?
    }

    private let state = LockedBox(State())
    var isClosedSnapshot: Bool { state.value.closed }
    var sentFrames: [(frame: WireFrame, isFinal: Bool)] { state.value.sentFrames }
    var sentRawWireFrames: [Data] { state.value.sentRawWireFrames }

    func setOnEnqueueHook(_ hook: (@Sendable (WireFrame) -> Void)?) {
        state.withLock { $0.onEnqueueHook = hook }
    }

    /// Waits up to `timeoutMs` for a held final write to be enqueued on this endpoint.
    /// Returns `true` iff a final write was actually enqueued before `timeoutMs`; returns `false`
    /// on timeout, cancellation, or if the endpoint closed without enqueueing a final write.
    func waitUntilFinalWriteQueued(timeoutMs: UInt64 = 10_000) async -> Bool {
        let token = state.withLock { s -> UInt64 in
            s.nextFinalWriteWaitToken &+= 1
            return s.nextFinalWriteWaitToken
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let (immediate, timer): (Bool?, DispatchSourceTimer?) = state.withLock { s in
                    if s.finalWriteQueued { return (true, nil) }
                    if s.closed || Task.isCancelled { return (false, nil) }
                    let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                    t.schedule(deadline: .now() + .milliseconds(Int(min(timeoutMs, 86_400_000))))
                    t.setEventHandler { [weak self] in
                        self?.resolveFinalWriteQueuedWaiter(matching: token, result: false)
                    }
                    s.finalWriteQueuedWaiter = (token, cont, t)
                    return (nil, t)
                }
                if let immediate {
                    cont.resume(returning: immediate)
                } else {
                    // Always resume unconditionally so a concurrent cancel never releases a suspended timer.
                    timer?.resume()
                }
            }
        } onCancel: {
            self.resolveFinalWriteQueuedWaiter(matching: token, result: false)
        }
    }

    private func resolveFinalWriteQueuedWaiter(matching token: UInt64, result: Bool) {
        let entry = state.withLock { s -> (CheckedContinuation<Bool, Never>, DispatchSourceTimer)? in
            guard let existing = s.finalWriteQueuedWaiter, existing.token == token else { return nil }
            s.finalWriteQueuedWaiter = nil
            return (existing.cont, existing.timer)
        }
        entry?.1.cancel()
        entry?.0.resume(returning: result)
    }

    init(
        connectionID: UUID = UUID(),
        remoteIPv4Hint: String?,
        boundary: LinkBoundary,
        failFinalWriteWith: SignalFailure?,
        holdFinalWrite: Bool = false,
        clock: VirtualSignalingClock? = nil
    ) {
        self.connectionID = connectionID
        self.remoteIPv4Hint = remoteIPv4Hint
        self.boundary = boundary
        self.failFinalWriteWith = failFinalWriteWith
        self.holdFinalWrite = holdFinalWrite
        self.virtualClock = clock
    }

    fileprivate func attachPeer(_ peer: LoopbackEndpointConnection) {
        state.withLock { $0.peer = peer }
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        if state.value.closed { return .failure(.cancelled) }
        return .success(boundary)
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        if state.value.closed { return .cancelled(connectStarted: false) }
        return .connected(boundary)
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        if let immediate = state.withLock({ s -> Result<WireFrame, SignalFailure>? in
            if s.closed { return .failure(.cancelled) }
            if !s.incoming.isEmpty { return .success(s.incoming.removeFirst()) }
            if s.peerClosed { return .failure(.cancelled) }
            return nil
        }) {
            return immediate
        }

        let timeoutTaskBox = LockedBox<Task<Void, Never>?>(nil)
        defer { timeoutTaskBox.value?.cancel() }

        return await withCheckedContinuation { cont in
            let registered: (immediate: Result<WireFrame, SignalFailure>?, token: UInt64) = state.withLock { s in
                if s.closed { return (.failure(.cancelled), 0) }
                if !s.incoming.isEmpty { return (.success(s.incoming.removeFirst()), 0) }
                if s.peerClosed { return (.failure(.cancelled), 0) }
                s.readWaitToken &+= 1
                let tok = s.readWaitToken
                s.readWaiter = cont
                return (nil, tok)
            }
            if let resolved = registered.immediate {
                cont.resume(returning: resolved)
                return
            }
            let tok = registered.token
            if let vClock = self.virtualClock {
                let tid = vClock.schedule(at: vClock.nowMs() &+ timeoutMs) { [weak self] in
                    guard let self else { return }
                    let waiter = self.state.withLock { s -> CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? in
                        guard s.readWaitToken == tok, let w = s.readWaiter else { return nil }
                        s.readWaiter = nil
                        s.readVirtualTimerID = nil
                        s.closed = true
                        return w
                    }
                    waiter?.resume(returning: .failure(.timeout))
                }
                let cancelNow = self.state.withLock { s -> Bool in
                    guard s.readWaitToken == tok, s.readWaiter != nil else { return true }
                    s.readVirtualTimerID = tid
                    return false
                }
                if cancelNow { vClock.cancelScheduled(tid) }
                return
            }
            let task = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int64(clamping: timeoutMs)))
                guard !Task.isCancelled, let self else { return }
                let waiter = self.state.withLock { s -> CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? in
                    guard s.readWaitToken == tok, let w = s.readWaiter else { return nil }
                    s.readWaiter = nil
                    s.closed = true
                    return w
                }
                waiter?.resume(returning: .failure(.timeout))
            }
            timeoutTaskBox.withLock { $0 = task }
        }
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let waiter = EnqueuedWriteWaiter()
        enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { waiter.resolve($0) }
        return await waiter.wait()
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        // Validate exact wire framing using Core FrameCodec (same path as production BSD sockets).
        guard let wire = try? FrameCodec.encode(frame),
              let decoded = try? FrameCodec.decodeSingle(wire, requireKnownType: false)
        else {
            completion(.failure(.malformed))
            return
        }
        if isFinal, let forcedErr = failFinalWriteWith {
            close()
            completion(.failure(forcedErr))
            return
        }
        let (peer, hook, queuedWaiter, held, timer, vClockForHeld): (
            LoopbackEndpointConnection?,
            (@Sendable (WireFrame) -> Void)?,
            (token: UInt64, cont: CheckedContinuation<Bool, Never>, timer: DispatchSourceTimer)?,
            Bool,
            DispatchSourceTimer?,
            VirtualSignalingClock?
        ) = state.withLock { s in
            s.watchHandler = nil
            if s.closed { return (nil, nil, nil, false, nil, nil) }
            s.sentFrames.append((decoded, isFinal))
            s.sentRawWireFrames.append(wire)
            if isFinal && holdFinalWrite {
                s.finalWriteQueued = true
                s.heldFinalWrite = (decoded, completion)
                let qw = s.finalWriteQueuedWaiter
                s.finalWriteQueuedWaiter = nil
                if let vClock = self.virtualClock {
                    return (s.peer, s.onEnqueueHook, qw, true, nil, vClock)
                }
                let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                t.schedule(deadline: .now() + .milliseconds(Int(min(timeoutMs, 86_400_000))))
                t.setEventHandler { [weak self] in
                    self?.timeoutHeldFinalWrite()
                }
                s.heldFinalWriteTimer = t
                return (s.peer, s.onEnqueueHook, qw, true, t, nil)
            }
            return (s.peer, s.onEnqueueHook, nil, false, nil, nil)
        }
        guard let peer else {
            if let timer {
                timer.cancel()
                timer.resume()
            }
            if let queuedWaiter {
                queuedWaiter.timer.cancel()
                queuedWaiter.cont.resume(returning: false)
            }
            completion(.failure(.cancelled))
            return
        }
        hook?(decoded)
        if held {
            if let vClockForHeld {
                let tid = vClockForHeld.schedule(at: vClockForHeld.nowMs() &+ timeoutMs) { [weak self] in
                    self?.timeoutHeldFinalWrite()
                }
                let cancelNow = state.withLock { s -> Bool in
                    guard !s.closed, s.heldFinalWrite != nil else { return true }
                    s.heldFinalWriteVirtualTimerID = tid
                    return false
                }
                if cancelNow { vClockForHeld.cancelScheduled(tid) }
            } else {
                timer?.resume()
            }
            if let queuedWaiter {
                queuedWaiter.timer.cancel()
                queuedWaiter.cont.resume(returning: true)
            }
            return
        }
        peer.deliver(frame: decoded, isFinal: isFinal)
        completion(.success(()))
    }

    @discardableResult
    func releaseHeldFinalWrite() -> Bool {
        let (peer, held, timer, vTimerID): (
            LoopbackEndpointConnection?,
            (frame: WireFrame, completion: @Sendable (Result<Void, SignalFailure>) -> Void)?,
            DispatchSourceTimer?,
            UInt64?
        ) = state.withLock { s in
            let t = s.heldFinalWriteTimer
            s.heldFinalWriteTimer = nil
            let vt = s.heldFinalWriteVirtualTimerID
            s.heldFinalWriteVirtualTimerID = nil
            guard !s.closed, let h = s.heldFinalWrite else {
                return (nil, nil, t, vt)
            }
            s.heldFinalWrite = nil
            return (s.peer, h, t, vt)
        }
        timer?.cancel()
        if let vTimerID { virtualClock?.cancelScheduled(vTimerID) }
        guard let held else { return false }
        if let peer {
            peer.deliver(frame: held.frame, isFinal: true)
            held.completion(.success(()))
            return true
        }
        held.completion(.failure(.cancelled))
        return false
    }

    private func timeoutHeldFinalWrite() {
        let (peer, waiter, held, timer, readVT, heldVT): (
            LoopbackEndpointConnection?,
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            (@Sendable (Result<Void, SignalFailure>) -> Void)?,
            DispatchSourceTimer?,
            UInt64?,
            UInt64?
        ) = state.withLock { s in
            let t = s.heldFinalWriteTimer
            s.heldFinalWriteTimer = nil
            let hvt = s.heldFinalWriteVirtualTimerID
            s.heldFinalWriteVirtualTimerID = nil
            guard !s.closed, let h = s.heldFinalWrite else {
                return (nil, nil, nil, t, nil, hvt)
            }
            s.heldFinalWrite = nil
            s.closed = true
            s.watchHandler = nil
            let w = s.readWaiter
            s.readWaiter = nil
            let rvt = s.readVirtualTimerID
            s.readVirtualTimerID = nil
            return (s.peer, w, h.completion, t, rvt, hvt)
        }
        timer?.cancel()
        if let readVT { virtualClock?.cancelScheduled(readVT) }
        if let heldVT { virtualClock?.cancelScheduled(heldVT) }
        waiter?.resume(returning: .failure(.cancelled))
        held?(.failure(.timeout))
        peer?.notifyPeerClosed()
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        let immediate: SignalFailure? = state.withLock { s in
            if s.closed { return .cancelled }
            if !s.incoming.isEmpty { return .malformed }
            if s.peerClosed { return .cancelled }
            s.watchHandler = onEvent
            return nil
        }
        if let immediate {
            close()
            return immediate
        }
        return nil
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        let immediate: SignalFailure? = state.withLock { s in
            if s.closed { return .cancelled }
            if !s.incoming.isEmpty { return .malformed }
            if s.peerClosed { return .cancelled }
            return nil
        }
        if let immediate {
            close()
            return immediate
        }
        return nil
    }

    func stopDisconnectWatch() {
        state.withLock { $0.watchHandler = nil }
    }

    func close() {
        let (waiter, peer, heldFinal, heldTimer, queuedWaiter, finalQueued, readVT, heldVT) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            LoopbackEndpointConnection?,
            (@Sendable (Result<Void, SignalFailure>) -> Void)?,
            DispatchSourceTimer?,
            (token: UInt64, cont: CheckedContinuation<Bool, Never>, timer: DispatchSourceTimer)?,
            Bool,
            UInt64?,
            UInt64?
        ) in
            if s.closed { return (nil, nil, nil, nil, nil, s.finalWriteQueued, nil, nil) }
            s.closed = true
            s.watchHandler = nil
            let w = s.readWaiter
            s.readWaiter = nil
            let rvt = s.readVirtualTimerID
            s.readVirtualTimerID = nil
            let hf = s.heldFinalWrite?.completion
            s.heldFinalWrite = nil
            let ht = s.heldFinalWriteTimer
            s.heldFinalWriteTimer = nil
            let hvt = s.heldFinalWriteVirtualTimerID
            s.heldFinalWriteVirtualTimerID = nil
            let qw = s.finalWriteQueuedWaiter
            s.finalWriteQueuedWaiter = nil
            return (w, s.peer, hf, ht, qw, s.finalWriteQueued, rvt, hvt)
        }
        heldTimer?.cancel()
        if let readVT { virtualClock?.cancelScheduled(readVT) }
        if let heldVT { virtualClock?.cancelScheduled(heldVT) }
        waiter?.resume(returning: .failure(.cancelled))
        heldFinal?(.failure(.cancelled))
        if let queuedWaiter {
            queuedWaiter.timer.cancel()
            queuedWaiter.cont.resume(returning: finalQueued)
        }
        peer?.notifyPeerClosed()
    }

    func closeAndWaitForDescriptorClosed() async {
        close()
    }

    private func deliver(frame: WireFrame, isFinal: Bool) {
        let (waiter, watcher, readVT) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            (@Sendable (SignalFailure) -> Void)?,
            UInt64?
        ) in
            if s.closed { return (nil, nil, nil) }
            if let h = s.watchHandler {
                s.watchHandler = nil
                s.closed = true
                return (nil, h, nil)
            }
            if isFinal {
                s.peerClosed = true
            }
            if let w = s.readWaiter {
                s.readWaiter = nil
                let rvt = s.readVirtualTimerID
                s.readVirtualTimerID = nil
                return (w, nil, rvt)
            }
            s.incoming.append(frame)
            return (nil, nil, nil)
        }
        if let readVT { virtualClock?.cancelScheduled(readVT) }
        waiter?.resume(returning: .success(frame))
        watcher?(.malformed)
    }

    private func notifyPeerClosed() {
        let (waiter, watcher, readVT) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            (@Sendable (SignalFailure) -> Void)?,
            UInt64?
        ) in
            s.peerClosed = true
            if let h = s.watchHandler {
                s.watchHandler = nil
                s.closed = true
                return (nil, h, nil)
            }
            if s.incoming.isEmpty, let w = s.readWaiter {
                s.readWaiter = nil
                let rvt = s.readVirtualTimerID
                s.readVirtualTimerID = nil
                return (w, nil, rvt)
            }
            return (nil, nil, nil)
        }
        if let readVT { virtualClock?.cancelScheduled(readVT) }
        waiter?.resume(returning: .failure(.cancelled))
        watcher?(.cancelled)
    }
}

final class BridgingPairingConnection: SignalingConnection, @unchecked Sendable {
    let base: MockSignalingConnection
    let onWrite: @Sendable (WireFrame) -> Void

    var connectionID: UUID { base.connectionID }
    var remoteIPv4Hint: String? { base.remoteIPv4Hint }
    var isClosedSnapshot: Bool { base.isClosedSnapshot }

    init(base: MockSignalingConnection, onWrite: @escaping @Sendable (WireFrame) -> Void) {
        self.base = base
        self.onWrite = onWrite
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        await base.startAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        await base.connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider)
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        await base.readFrame(timeoutMs: timeoutMs)
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let res = await base.writeFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs)
        if case .success = res {
            onWrite(frame)
        }
        return res
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        let onWrite = self.onWrite
        base.enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { res in
            if case .success = res {
                onWrite(frame)
            }
            completion(res)
        }
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        await base.startDisconnectWatch(onEvent: onEvent)
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        base.checkLiveBeforeTicketTransfer()
    }

    func stopDisconnectWatch() {
        base.stopDisconnectWatch()
    }

    func close() {
        base.close()
    }

    func closeAndWaitForDescriptorClosed() async {
        await base.closeAndWaitForDescriptorClosed()
    }
}

final class MockTransportListener: SignalingTransportListener, @unchecked Sendable {
    let localAddress: String
    let interfaceName: String
    let interfaceIndex: UInt32
    let port: UInt16

    private struct State {
        var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
        var onRuntimeFailure: (@Sendable (String) -> Void)?
        var startResult: Result<Void, SignalingBindError>
        var suspendStartUntilStop: Bool
        var startContinuation: CheckedContinuation<Result<Void, SignalingBindError>, Never>?
        var onStartEntered: (@Sendable () -> Void)?
        var stopGate: (@Sendable () async -> Void)?
        var stopped = false
    }

    private let state: LockedBox<State>
    var isStopped: Bool { state.value.stopped }

    init(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        port: UInt16,
        startResult: Result<Void, SignalingBindError> = .success(()),
        suspendStartUntilStop: Bool = false,
        onStartEntered: (@Sendable () -> Void)? = nil,
        stopGate: (@Sendable () async -> Void)? = nil
    ) {
        self.localAddress = localAddress
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.port = port
        self.state = LockedBox(
            State(
                startResult: startResult,
                suspendStartUntilStop: suspendStartUntilStop,
                onStartEntered: onStartEntered,
                stopGate: stopGate
            )
        )
    }

    func start(
        onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
        onRuntimeFailure: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, SignalingBindError> {
        let (shouldSuspend, immediateResult, entered) = state.withLock { s -> (
            Bool,
            Result<Void, SignalingBindError>,
            (@Sendable () -> Void)?
        ) in
            s.onNewConnection = onNewConnection
            s.onRuntimeFailure = onRuntimeFailure
            if s.stopped {
                return (false, .failure(.failed("Cancelled")), s.onStartEntered)
            }
            return (s.suspendStartUntilStop, s.startResult, s.onStartEntered)
        }
        entered?()
        if !shouldSuspend {
            return immediateResult
        }
        return await withCheckedContinuation { cont in
            let alreadyStopped = state.withLock { s -> Bool in
                if s.stopped { return true }
                s.startContinuation = cont
                return false
            }
            if alreadyStopped {
                cont.resume(returning: .failure(.failed("Cancelled")))
            }
        }
    }

    func stop() async {
        let (pendingStart, gate) = state.withLock { s -> (
            CheckedContinuation<Result<Void, SignalingBindError>, Never>?,
            (@Sendable () async -> Void)?
        ) in
            s.stopped = true
            s.onRuntimeFailure = nil
            let startCont = s.startContinuation
            s.startContinuation = nil
            let g = s.stopGate
            s.stopGate = nil
            return (startCont, g)
        }
        pendingStart?.resume(returning: .failure(.failed("Cancelled")))
        if let gate {
            await gate()
        }
    }

    /// Invokes the listener's captured `onNewConnection` handler (even after `stop()`, to test stale callback rejection).
    func accept(_ connection: any SignalingConnection) {
        state.value.onNewConnection?(connection)
    }

    func injectRuntimeFailure(_ reason: String) {
        state.value.onRuntimeFailure?(reason)
    }
}

final class MockTransportListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
    let created = LockedBox<[MockTransportListener]>([])
    let nextStartResult = LockedBox<Result<Void, SignalingBindError>>(.success(()))
    let nextSuspendStartUntilStop = LockedBox<Bool>(false)
    let nextOnStartEntered = LockedBox<(@Sendable () -> Void)?>(nil)
    let nextStopGate = LockedBox<(@Sendable () async -> Void)?>(nil)

    func makeListener(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        port: UInt16
    ) throws -> any SignalingTransportListener {
        let suspendStart = nextSuspendStartUntilStop.withLock { val -> Bool in
            let current = val
            val = false
            return current
        }
        let onEntered = nextOnStartEntered.withLock { val -> (@Sendable () -> Void)? in
            let current = val
            val = nil
            return current
        }
        let stopGate = nextStopGate.withLock { val -> (@Sendable () async -> Void)? in
            let current = val
            val = nil
            return current
        }
        let listener = MockTransportListener(
            localAddress: localAddress,
            interfaceName: interfaceName,
            interfaceIndex: interfaceIndex,
            port: port,
            startResult: nextStartResult.value,
            suspendStartUntilStop: suspendStart,
            onStartEntered: onEntered,
            stopGate: stopGate
        )
        created.withLock { $0.append(listener) }
        return listener
    }
}

final class MockTransportClientFactory: SignalingTransportClientFactory, @unchecked Sendable {
    let requested = LockedBox<[(local: String, interfaceName: String, interfaceIndex: UInt32, remote: String, port: UInt16)]>([])
    private let maker: @Sendable (String, String, UInt32, String, UInt16) throws -> any SignalingConnection

    init(maker: @escaping @Sendable (String, String, UInt16) throws -> any SignalingConnection) {
        self.maker = { local, _, _, remote, port in
            try maker(local, remote, port)
        }
    }

    init(fullMaker: @escaping @Sendable (String, String, UInt32, String, UInt16) throws -> any SignalingConnection) {
        self.maker = fullMaker
    }

    func makeConnection(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        remoteAddress: String,
        port: UInt16
    ) throws -> any SignalingConnection {
        requested.withLock { $0.append((localAddress, interfaceName, interfaceIndex, remoteAddress, port)) }
        return try maker(localAddress, interfaceName, interfaceIndex, remoteAddress, port)
    }
}

/// Controllable fake TCP connection for staggered parallel connect tests
/// (lost SYNs, refusal, delayed connects, and late winners arriving after `close()` or after another socket won).
final class ControllableConnectConnection: SignalingConnection, @unchecked Sendable {
    enum ConnectBehavior: Sendable {
        case immediate(Result<LinkBoundary, SignalFailure>)
        case immediateConnect(SignalingConnectResult)
        case delay(ms: UInt64, Result<LinkBoundary, SignalFailure>)
        case delayConnect(ms: UInt64, SignalingConnectResult)
        case hangUntilClosed
        /// Suspends until `resolveConnect(_:)` is called. When `ignoreCloseBeforeResume` is true,
        /// `close()` records the close call without unblocking `startAndResolveBoundary`, allowing a test
        /// to simulate a late kernel connect completion arriving after `close()` or after another attempt won.
        case manual(ignoreCloseBeforeResume: Bool)
    }

    let connectionID: UUID
    let remoteIPv4Hint: String?
    let createdAtMs: UInt64

    private struct State {
        var closed = false
        var closeCount = 0
        var didNotifyStart = false
        var startedAtMs: UInt64?
        var incomingFrames: [Result<WireFrame, SignalFailure>]
        var sentFrames: [(frame: WireFrame, isFinal: Bool)] = []
        var connectContinuation: CheckedContinuation<SignalingConnectResult, Never>?
        var connectWaitToken: UInt64 = 0
        var manualPendingResult: SignalingConnectResult?
        var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
        var readWaitToken: UInt64 = 0
        var watchHandler: (@Sendable (SignalFailure) -> Void)?
        var ignoreCloseBeforeResume: Bool
    }

    private let behavior: ConnectBehavior
    private let clock: any SignalingClock
    private let onConnectStarted: (@Sendable () -> Void)?
    private let onWrite: (@Sendable (WireFrame) -> Void)?
    private let state: LockedBox<State>

    var isClosedSnapshot: Bool { state.value.closed }
    var closeCount: Int { state.value.closeCount }
    var startedAtMs: UInt64? { state.value.startedAtMs }
    var sentFrames: [(frame: WireFrame, isFinal: Bool)] { state.value.sentFrames }

    private static func mapResult(_ result: Result<LinkBoundary, SignalFailure>) -> SignalingConnectResult {
        switch result {
        case .success(let boundary): return .connected(boundary)
        case .failure(.boundaryViolation): return .boundaryViolation
        case .failure(.cancelled): return .cancelled(connectStarted: true)
        case .failure(let err): return .transient(connectStarted: true, failure: err)
        }
    }

    init(
        connectionID: UUID = UUID(),
        remoteIPv4Hint: String?,
        behavior: ConnectBehavior,
        clock: any SignalingClock,
        incomingFrames: [Result<WireFrame, SignalFailure>] = [],
        onConnectStarted: (@Sendable () -> Void)? = nil,
        onWrite: (@Sendable (WireFrame) -> Void)? = nil
    ) {
        self.connectionID = connectionID
        self.remoteIPv4Hint = remoteIPv4Hint
        self.createdAtMs = clock.nowMs()
        self.behavior = behavior
        self.clock = clock
        self.onConnectStarted = onConnectStarted
        self.onWrite = onWrite
        let ignoreClose: Bool
        if case .manual(let ignore) = behavior {
            ignoreClose = ignore
        } else {
            ignoreClose = false
        }
        self.state = LockedBox(
            State(
                incomingFrames: incomingFrames,
                ignoreCloseBeforeResume: ignoreClose
            )
        )
    }

    func resolveConnect(_ result: Result<LinkBoundary, SignalFailure>) {
        resolveConnectExplicit(Self.mapResult(result))
    }

    func resolveConnectExplicit(_ result: SignalingConnectResult) {
        let cont = state.withLock { s -> CheckedContinuation<SignalingConnectResult, Never>? in
            if let c = s.connectContinuation {
                s.connectContinuation = nil
                return c
            }
            s.manualPendingResult = result
            return nil
        }
        cont?.resume(returning: result)
    }

    func pushIncoming(_ result: Result<WireFrame, SignalFailure>) {
        let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = state.withLock { s in
            if let cont = s.readWaiter {
                s.readWaiter = nil
                return cont
            }
            s.incomingFrames.append(result)
            return nil
        }
        waiter?.resume(returning: result)
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        await connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider).asBoundaryResult
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        let now = clock.nowMs()
        let alreadyClosed = state.withLock { s -> Bool in
            if s.startedAtMs == nil {
                s.startedAtMs = now
            }
            return s.closed && !s.ignoreCloseBeforeResume
        }
        onConnectStarted?()
        if alreadyClosed {
            return .cancelled(connectStarted: false)
        }

        switch behavior {
        case .immediate(let result):
            return Self.mapResult(result)

        case .immediateConnect(let result):
            return result

        case .delay(let delayMs, let result):
            return await runDelayedConnect(delayMs: delayMs, timeoutMs: timeoutMs, result: Self.mapResult(result))

        case .delayConnect(let delayMs, let result):
            return await runDelayedConnect(delayMs: delayMs, timeoutMs: timeoutMs, result: result)

        case .hangUntilClosed:
            let timerTaskBox = LockedBox<Task<Void, Never>?>(nil)
            defer { timerTaskBox.value?.cancel() }
            return await withCheckedContinuation { cont in
                let registered: (early: SignalingConnectResult?, token: UInt64) = state.withLock { s in
                    if s.closed { return (.cancelled(connectStarted: true), 0) }
                    s.connectWaitToken &+= 1
                    let tok = s.connectWaitToken
                    s.connectContinuation = cont
                    return (nil, tok)
                }
                if let early = registered.early {
                    cont.resume(returning: early)
                    return
                }
                let tok = registered.token
                let task = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int64(clamping: timeoutMs)))
                    guard !Task.isCancelled, let self else { return }
                    let c = self.state.withLock { s -> CheckedContinuation<SignalingConnectResult, Never>? in
                        guard s.connectWaitToken == tok, let cont = s.connectContinuation else { return nil }
                        s.connectContinuation = nil
                        s.closed = true
                        return cont
                    }
                    c?.resume(returning: .transient(connectStarted: true, failure: .timeout))
                }
                timerTaskBox.withLock { $0 = task }
            }

        case .manual(let ignoreCloseBeforeResume):
            return await withCheckedContinuation { cont in
                let immediate = state.withLock { s -> SignalingConnectResult? in
                    if let pending = s.manualPendingResult {
                        s.manualPendingResult = nil
                        return pending
                    }
                    if s.closed && !ignoreCloseBeforeResume {
                        return .cancelled(connectStarted: true)
                    }
                    s.connectContinuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        }
    }

    private func runDelayedConnect(
        delayMs: UInt64,
        timeoutMs: UInt64,
        result: SignalingConnectResult
    ) async -> SignalingConnectResult {
        let waitMs = min(delayMs, timeoutMs)
        let timerTaskBox = LockedBox<Task<Void, Never>?>(nil)
        defer { timerTaskBox.value?.cancel() }
        return await withCheckedContinuation { cont in
            let registered: (early: SignalingConnectResult?, token: UInt64) = state.withLock { s in
                if s.closed { return (.cancelled(connectStarted: result.didStartConnect), 0) }
                s.connectWaitToken &+= 1
                let tok = s.connectWaitToken
                s.connectContinuation = cont
                return (nil, tok)
            }
            if let early = registered.early {
                cont.resume(returning: early)
                return
            }
            let tok = registered.token
            let task = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int64(clamping: waitMs)))
                guard !Task.isCancelled, let self else { return }
                let outcome: SignalingConnectResult = (delayMs >= timeoutMs)
                    ? .transient(connectStarted: result.didStartConnect, failure: .timeout)
                    : result
                let c = self.state.withLock { s -> CheckedContinuation<SignalingConnectResult, Never>? in
                    guard s.connectWaitToken == tok, let cont = s.connectContinuation else { return nil }
                    s.connectContinuation = nil
                    return cont
                }
                c?.resume(returning: outcome)
            }
            timerTaskBox.withLock { $0 = task }
        }
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        if let immediate = state.withLock({ s -> Result<WireFrame, SignalFailure>? in
            if s.closed { return .failure(.cancelled) }
            if !s.incomingFrames.isEmpty { return s.incomingFrames.removeFirst() }
            return nil
        }) {
            return immediate
        }

        let timeoutTaskBox = LockedBox<Task<Void, Never>?>(nil)
        defer { timeoutTaskBox.value?.cancel() }

        return await withCheckedContinuation { cont in
            let registered: (immediate: Result<WireFrame, SignalFailure>?, token: UInt64) = state.withLock { s in
                if s.closed { return (.failure(.cancelled), 0) }
                if !s.incomingFrames.isEmpty { return (s.incomingFrames.removeFirst(), 0) }
                s.readWaitToken &+= 1
                let tok = s.readWaitToken
                s.readWaiter = cont
                return (nil, tok)
            }
            if let resolved = registered.immediate {
                cont.resume(returning: resolved)
                return
            }
            let tok = registered.token
            let task = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int64(clamping: timeoutMs)))
                guard !Task.isCancelled, let self else { return }
                let waiter = self.state.withLock { s -> CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? in
                    guard s.readWaitToken == tok, let w = s.readWaiter else { return nil }
                    s.readWaiter = nil
                    s.closed = true
                    return w
                }
                waiter?.resume(returning: .failure(.timeout))
            }
            timeoutTaskBox.withLock { $0 = task }
        }
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let waiter = EnqueuedWriteWaiter()
        enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { waiter.resolve($0) }
        return await waiter.wait()
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        let ok: Bool = state.withLock { s in
            s.watchHandler = nil
            if s.closed { return false }
            s.sentFrames.append((frame, isFinal))
            return true
        }
        guard ok else {
            completion(.failure(.cancelled))
            return
        }
        onWrite?(frame)
        completion(.success(()))
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        state.withLock { s in
            if s.closed { return .cancelled }
            s.watchHandler = onEvent
            return nil
        }
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        state.withLock { $0.closed ? .cancelled : nil }
    }

    func stopDisconnectWatch() {
        state.withLock { $0.watchHandler = nil }
    }

    func close() {
        let (connectCont, readWaiter) = state.withLock { s -> (
            CheckedContinuation<SignalingConnectResult, Never>?,
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
        ) in
            s.closed = true
            s.closeCount += 1
            s.watchHandler = nil
            let c: CheckedContinuation<SignalingConnectResult, Never>?
            if s.ignoreCloseBeforeResume {
                c = nil
            } else {
                c = s.connectContinuation
                s.connectContinuation = nil
            }
            let r = s.readWaiter
            s.readWaiter = nil
            return (c, r)
        }
        connectCont?.resume(returning: .cancelled(connectStarted: true))
        readWaiter?.resume(returning: .failure(.cancelled))
    }

    func closeAndWaitForDescriptorClosed() async {
        close()
    }
}

// MARK: - Virtual Time Clock and Fake Transport

/// Deterministic virtual-time `SignalingClock` supporting both `async` `sleep(untilMs:)`
/// (used by `SignalingClient`'s stagger and deadline loops) and synchronous timer callbacks
/// (used by `VirtualConnectConnection` for connect/read/write delays and timeouts).
final class VirtualSignalingClock: SignalingClock, DebugActivityTrackingClock, @unchecked Sendable {
    private final class SleepEntry: @unchecked Sendable {
        let id: UInt64
        let dueMs: UInt64
        let reacquireWork: Bool
        var cancelled = false
        var continuation: CheckedContinuation<Void, any Error>?

        init(id: UInt64, dueMs: UInt64, reacquireWork: Bool = false) {
            self.id = id
            self.dueMs = dueMs
            self.reacquireWork = reacquireWork
        }
    }

    private struct ScheduledCallback {
        let id: UInt64
        let dueMs: UInt64
        let action: @Sendable () -> Void
    }

    private struct State {
        var nowMs: UInt64
        var nextID: UInt64 = 1
        var sleepWaiters: [UInt64: SleepEntry] = [:]
        var callbacks: [UInt64: ScheduledCallback] = [:]
        var mutationSeq: UInt64 = 0
        var lastFiredSleepDueMs: UInt64?
        var activeWorkCount: Int = 0
    }

    private let state: LockedBox<State>

    init(startMs: UInt64 = 0) {
        self.state = LockedBox(State(nowMs: startMs))
    }

    func debugBeginWork() {
        state.withLock { s in
            s.activeWorkCount += 1
            s.mutationSeq &+= 1
        }
    }

    func debugEndWork() {
        state.withLock { s in
            s.activeWorkCount -= 1
            s.mutationSeq &+= 1
        }
    }

    func activeWorkCount() -> Int {
        state.value.activeWorkCount
    }

    /// Spawns a Task that holds a virtual-clock work token from BEFORE scheduling until AFTER
    /// `operation` completes (including any caller `done = true` flag), eliminating t=0 and return races.
    func spawnTracked<T: Sendable>(
        _ operation: @escaping @Sendable () async -> T
    ) -> Task<T, Never> {
        debugBeginWork()
        return Task {
            await DebugVirtualClockTaskLocal.$isTrackedByCaller.withValue(true) {
                defer { self.debugEndWork() }
                return await operation()
            }
        }
    }

    func nowMs() -> UInt64 {
        state.value.nowMs
    }

    func mutationSequence() -> UInt64 {
        state.value.mutationSeq
    }

    func lastFiredSleepDueMs() -> UInt64? {
        state.value.lastFiredSleepDueMs
    }

    func hasSleepWaiter(before limitMs: UInt64) -> Bool {
        state.withLock { s in
            s.sleepWaiters.values.contains { $0.dueMs < limitMs }
        }
    }

    func nextDueMs() -> UInt64? {
        state.withLock { s in
            let minSleep = s.sleepWaiters.values.map(\.dueMs).min()
            let minCallback = s.callbacks.values.map(\.dueMs).min()
            switch (minSleep, minCallback) {
            case (let a?, let b?): return min(a, b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }
    }

    func sleepWaiterDueTimes() -> [UInt64] {
        state.withLock { s in
            s.sleepWaiters.values.map(\.dueMs).sorted()
        }
    }

    func hasSleepWaiter(at dueMs: UInt64) -> Bool {
        state.withLock { s in
            s.sleepWaiters.values.contains { $0.dueMs == dueMs }
        }
    }

    func debugWaitSnapshot() -> String {
        state.withLockIfAvailable { s in
            let sleeps = s.sleepWaiters.values
                .sorted { ($0.dueMs, $0.id) < ($1.dueMs, $1.id) }
                .map { "id=\($0.id)@due=\($0.dueMs)(cancelled=\($0.cancelled),hasCont=\($0.continuation != nil))" }
                .joined(separator: ",")
            let cbs = s.callbacks.values
                .sorted { ($0.dueMs, $0.id) < ($1.dueMs, $1.id) }
                .map { "id=\($0.id)@due=\($0.dueMs)" }
                .joined(separator: ",")
            return "VirtualClock(nowMs=\(s.nowMs),seq=\(s.mutationSeq),sleeps=[\(sleeps)],callbacks=[\(cbs)])"
        } ?? "VirtualClock(<LOCK_HELD>)"
    }

    func withLockHeldForTesting(_ body: @Sendable () -> Void) {
        state.withLockHeldForTesting(body)
    }

    func sleep(untilMs deadlineMs: UInt64) async throws {
        try await sleepImpl(untilMs: deadlineMs, reacquireWork: false)
    }

    func debugSleepReacquiringWork(untilMs deadlineMs: UInt64) async throws {
        try await sleepImpl(untilMs: deadlineMs, reacquireWork: true)
    }

    private func sleepImpl(untilMs deadlineMs: UInt64, reacquireWork: Bool) async throws {
        let entry = state.withLock { s -> SleepEntry in
            let id = s.nextID
            s.nextID &+= 1
            return SleepEntry(id: id, dueMs: deadlineMs, reacquireWork: reacquireWork)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { s in
                    if entry.cancelled || Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    if s.nowMs >= deadlineMs {
                        return .success(())
                    }
                    entry.continuation = cont
                    s.sleepWaiters[entry.id] = entry
                    if reacquireWork {
                        s.activeWorkCount -= 1
                    }
                    s.mutationSeq &+= 1
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<Void, any Error>? = state.withLock { s in
                entry.cancelled = true
                _ = s.sleepWaiters.removeValue(forKey: entry.id)
                let c = entry.continuation
                entry.continuation = nil
                if c != nil && entry.reacquireWork {
                    s.activeWorkCount += 1
                }
                s.mutationSeq &+= 1
                return c
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    @discardableResult
    func schedule(at dueMs: UInt64, action: @escaping @Sendable () -> Void) -> UInt64 {
        let (id, runNow): (UInt64, Bool) = state.withLock { s in
            let id = s.nextID
            s.nextID &+= 1
            if s.nowMs >= dueMs {
                s.mutationSeq &+= 1
                return (id, true)
            }
            s.callbacks[id] = ScheduledCallback(id: id, dueMs: dueMs, action: action)
            s.mutationSeq &+= 1
            return (id, false)
        }
        if runNow {
            action()
        }
        return id
    }

    func cancelScheduled(_ id: UInt64) {
        state.withLock { s in
            if s.callbacks.removeValue(forKey: id) != nil {
                s.mutationSeq &+= 1
            }
        }
    }

    /// Sets virtual time to `targetMs` (clamped monotonic) and fires every sleep waiter and
    /// scheduled callback whose `dueMs <= nowMs` in `(dueMs, id)` order.
    func advanceAndFire(to targetMs: UInt64) {
        enum FireItem {
            case sleep(CheckedContinuation<Void, any Error>)
            case callback(@Sendable () -> Void)
        }

        let items: [FireItem] = state.withLock { s in
            if targetMs > s.nowMs {
                s.nowMs = targetMs
            }
            let now = s.nowMs
            var due: [(dueMs: UInt64, id: UInt64, item: FireItem)] = []

            for entry in s.sleepWaiters.values where entry.dueMs <= now {
                _ = s.sleepWaiters.removeValue(forKey: entry.id)
                if let cont = entry.continuation {
                    entry.continuation = nil
                    if entry.reacquireWork {
                        s.activeWorkCount += 1
                    }
                    s.lastFiredSleepDueMs = entry.dueMs
                    due.append((entry.dueMs, entry.id, .sleep(cont)))
                }
            }
            for cb in s.callbacks.values where cb.dueMs <= now {
                _ = s.callbacks.removeValue(forKey: cb.id)
                due.append((cb.dueMs, cb.id, .callback(cb.action)))
            }
            if !due.isEmpty {
                s.mutationSeq &+= 1
            }
            due.sort { ($0.dueMs, $0.id) < ($1.dueMs, $1.id) }
            return due.map(\.item)
        }

        for item in items {
            switch item {
            case .sleep(let cont):
                cont.resume(returning: ())
            case .callback(let action):
                action()
            }
        }
    }

    /// Polls until `predicate()` returns `true` (bounded by real wall-clock timeout).
    @discardableResult
    func waitUntil(
        wallTimeoutMs: UInt64 = 20_000,
        _ predicate: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(clamping: wallTimeoutMs))
        while !predicate() {
            if ContinuousClock.now >= deadline {
                return predicate()
            }
            await Task.yield()
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    /// Waits briefly until `pendingCount() == 0`, `activeWorkCount() == 0`, `readyToAdvance()` (if supplied) is `true`,
    /// and virtual-clock registrations settle.
    /// Returns `true` iff `isDone()` became true or readiness settled before `wallTimeoutMs`;
    /// returns `false` if the wall-clock barrier expired while an unresolved transition remained.
    @discardableResult
    func settle(
        isDone: @escaping @Sendable () -> Bool,
        pendingCount: @escaping @Sendable () -> Int = { 0 },
        readyToAdvance: (@Sendable () -> Bool)? = nil,
        wallTimeoutMs: UInt64 = 20_000
    ) async -> Bool {
        var stableCycles = 0
        var lastSeq = mutationSequence()
        let start = ContinuousClock.now
        let deadline = start + .milliseconds(Int64(clamping: wallTimeoutMs))
        let firstRegistrationDeadline = start + .milliseconds(Int64(min(isSlowMachine ? 5_000 : 1_500, wallTimeoutMs)))
        while !isDone() && ContinuousClock.now < deadline {
            await Task.yield()
            if isDone() { return true }
            let pending = pendingCount()
            let activeWork = activeWorkCount()
            let seq = mutationSequence()
            if readyToAdvance == nil && seq == 0 && activeWork == 0 && nowMs() == 0 && ContinuousClock.now < firstRegistrationDeadline {
                stableCycles = 0
                try? await Task.sleep(for: .milliseconds(1))
                continue
            }
            let ready = readyToAdvance?() ?? true
            if pending == 0 && activeWork == 0 && ready && seq == lastSeq {
                stableCycles += 1
                let requiredCycles = (readyToAdvance != nil) ? 2 : (isSlowMachine ? 10 : 4)
                if stableCycles >= requiredCycles {
                    return true
                }
                if readyToAdvance == nil {
                    try? await Task.sleep(for: .milliseconds(1))
                }
            } else {
                stableCycles = 0
                lastSeq = seq
                if pending > 0 || activeWork > 0 || !ready {
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
        }
        return isDone()
    }

    /// Advances virtual time event-by-event up to `targetMs`, settling all triggered tasks at each
    /// virtual timestamp, stopping early once `stopWhen()` becomes `true`.
    /// Returns `false` immediately (without advancing further) if any settlement barrier expires.
    @discardableResult
    func run(
        until targetMs: UInt64,
        pendingCount: @escaping @Sendable () -> Int = { 0 },
        readyToAdvance: (@Sendable () -> Bool)? = nil,
        wallTimeoutMs: UInt64 = 20_000,
        stopWhen: @escaping @Sendable () -> Bool
    ) async -> Bool {
        guard await settle(
            isDone: stopWhen,
            pendingCount: pendingCount,
            readyToAdvance: readyToAdvance,
            wallTimeoutMs: wallTimeoutMs
        ) else {
            return false
        }
        while !stopWhen() {
            guard let next = nextDueMs(), next <= targetMs else {
                if !stopWhen(), nowMs() < targetMs {
                    advanceAndFire(to: targetMs)
                    guard await settle(
                        isDone: stopWhen,
                        pendingCount: pendingCount,
                        readyToAdvance: readyToAdvance,
                        wallTimeoutMs: wallTimeoutMs
                    ) else {
                        return false
                    }
                }
                return true
            }
            advanceAndFire(to: next)
            guard await settle(
                isDone: stopWhen,
                pendingCount: pendingCount,
                readyToAdvance: readyToAdvance,
                wallTimeoutMs: wallTimeoutMs
            ) else {
                return false
            }
        }
        return true
    }
}

/// Lifecycle event recorded by `VirtualNetworkTransport` for strict ordering assertions.
enum VirtualSocketEvent: Equatable, Sendable {
    case open(index: Int, atMs: UInt64, openCountAfter: Int)
    case close(index: Int, atMs: UInt64, openCountAfter: Int)
}

/// Fake TCP connection driven exclusively by `VirtualSignalingClock` (zero wall-clock sleeps).
final class VirtualConnectConnection: SignalingConnection, DebugActivityTrackingConnection, @unchecked Sendable {
    enum ConnectPlan: Sendable {
        case immediate(Result<LinkBoundary, SignalFailure>)
        case immediateConnect(SignalingConnectResult)
        case afterDelayMs(UInt64, Result<LinkBoundary, SignalFailure>)
        case afterDelayConnect(UInt64, SignalingConnectResult)
        case hangUntilClosed
        case manual(ignoreCloseBeforeResume: Bool)
    }

    let index: Int
    let connectionID: UUID
    let remoteIPv4Hint: String?
    let createdAtMs: UInt64

    private struct State {
        var closed = false
        var closeCount = 0
        var didNotifyStart = false
        var startedAtMs: UInt64?
        var connectContinuation: CheckedContinuation<SignalingConnectResult, Never>?
        var connectReacquireWork = false
        var connectTimerID: UInt64?
        var manualPendingResult: SignalingConnectResult?
        var ignoreCloseBeforeResume: Bool

        var incomingFrames: [(delayMs: UInt64, result: Result<WireFrame, SignalFailure>)]
        var sentFrames: [(frame: WireFrame, isFinal: Bool, atMs: UInt64)] = []
        var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
        var readReacquireWork = false
        var readSetupInFlight = false
        var readTimeoutTimerID: UInt64?
        var readDeliverTimerID: UInt64?
        var writeWaiter: (@Sendable (Result<Void, SignalFailure>) -> Void)?
        var writeTimerID: UInt64?
        var writeHoldManual: Bool
        var writeDelayMs: UInt64
        var watchHandler: (@Sendable (SignalFailure) -> Void)?
        var descriptorReleased = false
        var closeReleaseWaiters: [(cont: CheckedContinuation<Void, Never>, reacquireWork: Bool)] = []
        var readTimeoutMsHistory: [UInt64] = []
    }

    private let plan: ConnectPlan
    private let clock: VirtualSignalingClock
    private let asyncCloseDelayMs: UInt64
    private let onStartEntered: (@Sendable () -> Void)?
    private let onFirstClose: (@Sendable (Int, UUID, UInt64) -> Void)?
    private let onWriteEntered: (@Sendable (WireFrame) -> Void)?
    private let onReadEntered: (@Sendable () -> Void)?
    private let state: LockedBox<State>

    var isClosedSnapshot: Bool { state.value.closed }
    var closeCount: Int { state.value.closeCount }
    var startedAtMs: UInt64? { state.value.startedAtMs }
    var sentFrames: [(frame: WireFrame, isFinal: Bool, atMs: UInt64)] { state.value.sentFrames }
    var readTimeoutMsHistory: [UInt64] { state.value.readTimeoutMsHistory }
    var hasActiveCloseReleaseWaiter: Bool { state.withLock { !$0.closeReleaseWaiters.isEmpty } }
    var hasActiveIOWaiter: Bool { state.withLock { !$0.closed && ($0.readWaiter != nil || $0.writeWaiter != nil || $0.writeTimerID != nil) } }
    var isAwaitingTransition: Bool {
        state.withLock { s in
            if s.readSetupInFlight { return true }
            guard s.didNotifyStart && s.connectContinuation == nil && s.connectTimerID == nil else {
                return false
            }
            // Non-connected completion (or connect timeout) awaits `handleAttemptOutcome -> close()`.
            if s.closed {
                return s.closeCount == 0
            }
            // Connected socket awaits `handleAttemptOutcome -> openSession -> readFrame()/writeFrame()` (or completion).
            return s.readWaiter == nil && s.writeWaiter == nil && s.writeTimerID == nil
        }
    }

    func debugWaitSnapshot() -> String {
        state.withLockIfAvailable { s in
            "VConn#\(index)(created=\(createdAtMs),started=\(String(describing: s.startedAtMs)),closed=\(s.closed),descRel=\(s.descriptorReleased),connectCont=\(s.connectContinuation != nil),connectTmr=\(String(describing: s.connectTimerID)),readWaiter=\(s.readWaiter != nil),readToTmr=\(String(describing: s.readTimeoutTimerID)),readDelTmr=\(String(describing: s.readDeliverTimerID)),writeWaiter=\(s.writeWaiter != nil),writeTmr=\(String(describing: s.writeTimerID)),closeRelWaiters=\(s.closeReleaseWaiters.count),inQ=\(s.incomingFrames.count))"
        } ?? "VConn#\(index)(<LOCK_HELD>)"
    }

    private static func mapResult(_ result: Result<LinkBoundary, SignalFailure>) -> SignalingConnectResult {
        switch result {
        case .success(let boundary): return .connected(boundary)
        case .failure(.boundaryViolation): return .boundaryViolation
        case .failure(.cancelled): return .cancelled(connectStarted: true)
        case .failure(let err): return .transient(connectStarted: true, failure: err)
        }
    }

    init(
        index: Int,
        connectionID: UUID = UUID(),
        remoteIPv4Hint: String?,
        plan: ConnectPlan,
        clock: VirtualSignalingClock,
        incomingFrames: [(delayMs: UInt64, result: Result<WireFrame, SignalFailure>)] = [],
        writeDelayMs: UInt64 = 0,
        holdWriteManual: Bool = false,
        asyncCloseDelayMs: UInt64 = 0,
        onStartEntered: (@Sendable () -> Void)? = nil,
        onFirstClose: (@Sendable (Int, UUID, UInt64) -> Void)? = nil,
        onWriteEntered: (@Sendable (WireFrame) -> Void)? = nil,
        onReadEntered: (@Sendable () -> Void)? = nil
    ) {
        self.index = index
        self.connectionID = connectionID
        self.remoteIPv4Hint = remoteIPv4Hint
        self.createdAtMs = clock.nowMs()
        self.plan = plan
        self.clock = clock
        self.asyncCloseDelayMs = asyncCloseDelayMs
        self.onStartEntered = onStartEntered
        self.onFirstClose = onFirstClose
        self.onWriteEntered = onWriteEntered
        self.onReadEntered = onReadEntered
        let ignoreClose: Bool
        if case .manual(let ignore) = plan {
            ignoreClose = ignore
        } else {
            ignoreClose = false
        }
        self.state = LockedBox(
            State(
                ignoreCloseBeforeResume: ignoreClose,
                incomingFrames: incomingFrames,
                writeHoldManual: holdWriteManual,
                writeDelayMs: writeDelayMs
            )
        )
    }

    /// Manually delivers a connect result (used to test a closed/evicted socket connecting late).
    func resolveConnect(_ result: Result<LinkBoundary, SignalFailure>) {
        resolveConnectExplicit(Self.mapResult(result))
    }

    func resolveConnectExplicit(_ result: SignalingConnectResult) {
        let (cont, reacquire, timerID) = state.withLock { s -> (CheckedContinuation<SignalingConnectResult, Never>?, Bool, UInt64?) in
            let tid = s.connectTimerID
            s.connectTimerID = nil
            if let c = s.connectContinuation {
                let req = s.connectReacquireWork
                s.connectContinuation = nil
                s.connectReacquireWork = false
                return (c, req, tid)
            }
            s.manualPendingResult = result
            return (nil, false, tid)
        }
        if let timerID { clock.cancelScheduled(timerID) }
        if cont != nil && reacquire { clock.debugBeginWork() }
        cont?.resume(returning: result)
    }

    /// Manually completes a held `writeFrame` (when `holdWriteManual == true`).
    func resolveWrite(_ result: Result<Void, SignalFailure>) {
        let (cb, timerID) = state.withLock { s -> ((@Sendable (Result<Void, SignalFailure>) -> Void)?, UInt64?) in
            let tid = s.writeTimerID
            s.writeTimerID = nil
            let w = s.writeWaiter
            s.writeWaiter = nil
            return (w, tid)
        }
        if let timerID { clock.cancelScheduled(timerID) }
        cb?(result)
    }

    private func notifyStartEnteredOnce() {
        let shouldNotify = state.withLock { s -> Bool in
            guard !s.didNotifyStart else { return false }
            s.didNotifyStart = true
            return true
        }
        if shouldNotify {
            onStartEntered?()
        }
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        await connectAndResolveBoundary(timeoutMs: timeoutMs, interfaceProvider: interfaceProvider).asBoundaryResult
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        await connectAndResolveBoundaryImpl(
            timeoutMs: timeoutMs,
            interfaceProvider: interfaceProvider,
            reacquireWork: false
        )
    }

    func debugConnectAndResolveReacquiringWork(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        await connectAndResolveBoundaryImpl(
            timeoutMs: timeoutMs,
            interfaceProvider: interfaceProvider,
            reacquireWork: true
        )
    }

    private func connectAndResolveBoundaryImpl(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider,
        reacquireWork: Bool
    ) async -> SignalingConnectResult {
        let now = clock.nowMs()
        let alreadyClosed = state.withLock { s -> Bool in
            if s.startedAtMs == nil { s.startedAtMs = now }
            return s.closed && !s.ignoreCloseBeforeResume
        }
        if alreadyClosed {
            notifyStartEnteredOnce()
            return .cancelled(connectStarted: false)
        }

        switch plan {
        case .immediate(let result):
            let mapped = Self.mapResult(result)
            if case .connected = mapped { } else { markClosedInternally() }
            notifyStartEnteredOnce()
            return mapped

        case .immediateConnect(let result):
            if case .connected = result { } else { markClosedInternally() }
            notifyStartEnteredOnce()
            return result

        case .afterDelayMs(let delayMs, let result):
            return await runVirtualDelayedConnect(now: now, delayMs: delayMs, timeoutMs: timeoutMs, result: Self.mapResult(result), reacquireWork: reacquireWork)

        case .afterDelayConnect(let delayMs, let result):
            return await runVirtualDelayedConnect(now: now, delayMs: delayMs, timeoutMs: timeoutMs, result: result, reacquireWork: reacquireWork)

        case .hangUntilClosed:
            return await withCheckedContinuation { cont in
                let early: SignalingConnectResult? = state.withLock { s in
                    if s.closed { return .cancelled(connectStarted: true) }
                    s.connectContinuation = cont
                    s.connectReacquireWork = reacquireWork
                    return nil
                }
                if let early {
                    notifyStartEnteredOnce()
                    cont.resume(returning: early)
                    return
                }
                let timerID = clock.schedule(at: now &+ timeoutMs) { [weak self] in
                    guard let self else { return }
                    let (pending, req) = self.state.withLock { s -> (CheckedContinuation<SignalingConnectResult, Never>?, Bool) in
                        s.connectTimerID = nil
                        let c = s.connectContinuation
                        let r = s.connectReacquireWork
                        s.connectContinuation = nil
                        s.connectReacquireWork = false
                        return (c, r)
                    }
                    if pending != nil {
                        self.markClosedInternally()
                        if req { self.clock.debugBeginWork() }
                    }
                    pending?.resume(returning: .transient(connectStarted: true, failure: .timeout))
                }
                let shouldCancel = state.withLock { s -> Bool in
                    if s.connectContinuation == nil { return true }
                    s.connectTimerID = timerID
                    return false
                }
                if shouldCancel { clock.cancelScheduled(timerID) }
                notifyStartEnteredOnce()
                if reacquireWork { clock.debugEndWork() }
            }

        case .manual(let ignoreCloseBeforeResume):
            return await withCheckedContinuation { cont in
                let immediate: SignalingConnectResult? = state.withLock { s in
                    if let pending = s.manualPendingResult {
                        s.manualPendingResult = nil
                        return pending
                    }
                    if s.closed && !ignoreCloseBeforeResume {
                        return .cancelled(connectStarted: true)
                    }
                    s.connectContinuation = cont
                    s.connectReacquireWork = reacquireWork
                    return nil
                }
                notifyStartEnteredOnce()
                if let immediate {
                    cont.resume(returning: immediate)
                } else if reacquireWork {
                    clock.debugEndWork()
                }
            }
        }
    }

    private func runVirtualDelayedConnect(
        now: UInt64,
        delayMs: UInt64,
        timeoutMs: UInt64,
        result: SignalingConnectResult,
        reacquireWork: Bool
    ) async -> SignalingConnectResult {
        await withCheckedContinuation { cont in
            let early: SignalingConnectResult? = state.withLock { s in
                if s.closed { return .cancelled(connectStarted: result.didStartConnect) }
                s.connectContinuation = cont
                s.connectReacquireWork = reacquireWork
                return nil
            }
            if let early {
                notifyStartEnteredOnce()
                cont.resume(returning: early)
                return
            }
            let fireAtMs = now &+ min(delayMs, timeoutMs)
            let outcome: SignalingConnectResult = (delayMs >= timeoutMs)
                ? .transient(connectStarted: result.didStartConnect, failure: .timeout)
                : result
            let timerID = clock.schedule(at: fireAtMs) { [weak self] in
                guard let self else { return }
                let (pending, req) = self.state.withLock { s -> (CheckedContinuation<SignalingConnectResult, Never>?, Bool) in
                    s.connectTimerID = nil
                    let c = s.connectContinuation
                    let r = s.connectReacquireWork
                    s.connectContinuation = nil
                    s.connectReacquireWork = false
                    return (c, r)
                }
                if pending != nil {
                    if case .connected = outcome { } else { self.markClosedInternally() }
                    if req { self.clock.debugBeginWork() }
                }
                pending?.resume(returning: outcome)
            }
            let shouldCancel = state.withLock { s -> Bool in
                if s.connectContinuation == nil { return true }
                s.connectTimerID = timerID
                return false
            }
            if shouldCancel { clock.cancelScheduled(timerID) }
            notifyStartEnteredOnce()
            if reacquireWork { clock.debugEndWork() }
        }
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        await readFrameImpl(timeoutMs: timeoutMs, reacquireWork: false)
    }

    func debugReadFrameReacquiringWork(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        await readFrameImpl(timeoutMs: timeoutMs, reacquireWork: true)
    }

    private func readFrameImpl(timeoutMs: UInt64, reacquireWork: Bool) async -> Result<WireFrame, SignalFailure> {
        let now = clock.nowMs()
        let nextAction: (immediate: Result<WireFrame, SignalFailure>?, delayed: (delayMs: UInt64, result: Result<WireFrame, SignalFailure>)?) = state.withLock { s in
            s.readTimeoutMsHistory.append(timeoutMs)
            if s.closed { return (.failure(.cancelled), nil) }
            if !s.incomingFrames.isEmpty {
                let item = s.incomingFrames.removeFirst()
                if item.delayMs == 0 {
                    return (item.result, nil)
                }
                s.readSetupInFlight = true
                return (nil, item)
            }
            s.readSetupInFlight = true
            return (nil, nil)
        }
        if let immediate = nextAction.immediate {
            onReadEntered?()
            return immediate
        }

        return await withCheckedContinuation { cont in
            let alreadyClosed = state.withLock { s -> Bool in
                if s.closed {
                    s.readSetupInFlight = false
                    return true
                }
                s.readWaiter = cont
                s.readReacquireWork = reacquireWork
                return false
            }
            if alreadyClosed {
                onReadEntered?()
                cont.resume(returning: .failure(.cancelled))
                return
            }

            var deliverTimerID: UInt64?
            if let delayed = nextAction.delayed {
                deliverTimerID = clock.schedule(at: now &+ delayed.delayMs) { [weak self] in
                    guard let self else { return }
                    let (w, req, tID) = self.state.withLock { s -> (CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?, Bool, UInt64?) in
                        s.readDeliverTimerID = nil
                        let t = s.readTimeoutTimerID
                        s.readTimeoutTimerID = nil
                        let waiter = s.readWaiter
                        let r = s.readReacquireWork
                        s.readWaiter = nil
                        s.readReacquireWork = false
                        return (waiter, r, t)
                    }
                    if let tID { self.clock.cancelScheduled(tID) }
                    if w != nil && req { self.clock.debugBeginWork() }
                    w?.resume(returning: delayed.result)
                }
            }

            let timeoutTimerID = clock.schedule(at: now &+ timeoutMs) { [weak self] in
                guard let self else { return }
                let (w, req, deliverID) = self.state.withLock { s -> (CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?, Bool, UInt64?) in
                    s.readTimeoutTimerID = nil
                    let d = s.readDeliverTimerID
                    s.readDeliverTimerID = nil
                    let waiter = s.readWaiter
                    let r = s.readReacquireWork
                    s.readWaiter = nil
                    s.readReacquireWork = false
                    return (waiter, r, d)
                }
                if let deliverID { self.clock.cancelScheduled(deliverID) }
                if w != nil {
                    self.markClosedInternally()
                    if req { self.clock.debugBeginWork() }
                }
                w?.resume(returning: .failure(.timeout))
            }

            let cancelBoth = state.withLock { s -> Bool in
                s.readSetupInFlight = false
                if s.readWaiter == nil { return true }
                s.readTimeoutTimerID = timeoutTimerID
                s.readDeliverTimerID = deliverTimerID
                return false
            }
            if cancelBoth {
                clock.cancelScheduled(timeoutTimerID)
                if let deliverTimerID { clock.cancelScheduled(deliverTimerID) }
            }
            onReadEntered?()
            if reacquireWork { clock.debugEndWork() }
        }
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let waiter = EnqueuedWriteWaiter()
        enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { waiter.resolve($0) }
        return await waiter.wait()
    }

    func debugWriteFrameReacquiringWork(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let waiter = EnqueuedWriteWaiter()
        let clockRef = clock
        let endedWork = LockedBox(false)
        enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { res in
            if endedWork.withLock({ let was = $0; $0 = true; return was }) {
                clockRef.debugBeginWork()
            }
            waiter.resolve(res)
        }
        if endedWork.withLock({ let was = $0; if !was { $0 = true }; return !was }) {
            clockRef.debugEndWork()
        }
        return await waiter.wait()
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        let now = clock.nowMs()
        let (closed, holdManual, delayMs) = state.withLock { s -> (Bool, Bool, UInt64) in
            s.watchHandler = nil
            return (s.closed, s.writeHoldManual, s.writeDelayMs)
        }
        if closed {
            completion(.failure(.cancelled))
            return
        }
        if holdManual {
            let stored = state.withLock { s -> Bool in
                guard !s.closed else { return false }
                s.writeWaiter = completion
                return true
            }
            guard stored else {
                completion(.failure(.cancelled))
                return
            }
            let tid = clock.schedule(at: now &+ timeoutMs) { [weak self] in
                guard let self else { return }
                let cb = self.state.withLock { s -> (@Sendable (Result<Void, SignalFailure>) -> Void)? in
                    s.writeTimerID = nil
                    let w = s.writeWaiter
                    s.writeWaiter = nil
                    return w
                }
                if cb != nil { self.markClosedInternally() }
                cb?(.failure(.timeout))
            }
            let shouldCancel = state.withLock { s -> Bool in
                if s.writeWaiter == nil { return true }
                s.writeTimerID = tid
                return false
            }
            if shouldCancel { clock.cancelScheduled(tid) }
            onWriteEntered?(frame)
            return
        }
        if delayMs == 0 {
            let ok = state.withLock { s -> Bool in
                guard !s.closed else { return false }
                s.sentFrames.append((frame, isFinal, now))
                return true
            }
            onWriteEntered?(frame)
            completion(ok ? .success(()) : .failure(.cancelled))
            return
        }
        let stored = state.withLock { s -> Bool in
            guard !s.closed else { return false }
            s.writeWaiter = completion
            return true
        }
        guard stored else {
            completion(.failure(.cancelled))
            return
        }
        let tid = clock.schedule(at: now &+ min(delayMs, timeoutMs)) { [weak self] in
            guard let self else { return }
            let timedOut = delayMs >= timeoutMs
            let cb = self.state.withLock { s -> (@Sendable (Result<Void, SignalFailure>) -> Void)? in
                s.writeTimerID = nil
                let w = s.writeWaiter
                s.writeWaiter = nil
                if !timedOut && !s.closed {
                    s.sentFrames.append((frame, isFinal, self.clock.nowMs()))
                }
                return w
            }
            if timedOut && cb != nil { self.markClosedInternally() }
            cb?(timedOut ? .failure(.timeout) : .success(()))
        }
        let shouldCancel = state.withLock { s -> Bool in
            if s.writeWaiter == nil { return true }
            s.writeTimerID = tid
            return false
        }
        if shouldCancel { clock.cancelScheduled(tid) }
        onWriteEntered?(frame)
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        state.withLock { s in
            if s.closed { return .cancelled }
            s.watchHandler = onEvent
            return nil
        }
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        state.withLock { $0.closed ? .cancelled : nil }
    }

    func stopDisconnectWatch() {
        state.withLock { $0.watchHandler = nil }
    }

    func close() {
        let now = clock.nowMs()
        let (firstClose, connectCont, connectReq, readWaiter, readReq, writeWaiter, timerIDs) = state.withLock { s -> (
            Bool,
            CheckedContinuation<SignalingConnectResult, Never>?,
            Bool,
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            Bool,
            (@Sendable (Result<Void, SignalFailure>) -> Void)?,
            [UInt64]
        ) in
            let wasClosed = s.closed
            s.closed = true
            s.closeCount += 1
            s.watchHandler = nil

            var timers: [UInt64] = []
            if !s.ignoreCloseBeforeResume, let t = s.connectTimerID {
                s.connectTimerID = nil
                timers.append(t)
            }
            if let t = s.readTimeoutTimerID {
                s.readTimeoutTimerID = nil
                timers.append(t)
            }
            if let t = s.readDeliverTimerID {
                s.readDeliverTimerID = nil
                timers.append(t)
            }
            if let t = s.writeTimerID {
                s.writeTimerID = nil
                timers.append(t)
            }

            let c: CheckedContinuation<SignalingConnectResult, Never>?
            let cReq: Bool
            if s.ignoreCloseBeforeResume {
                c = nil
                cReq = false
            } else {
                c = s.connectContinuation
                cReq = s.connectReacquireWork
                s.connectContinuation = nil
                s.connectReacquireWork = false
            }
            let r = s.readWaiter
            let rReq = s.readReacquireWork
            s.readWaiter = nil
            s.readReacquireWork = false
            let w = s.writeWaiter
            s.writeWaiter = nil
            return (!wasClosed, c, cReq, r, rReq, w, timers)
        }

        for tid in timerIDs { clock.cancelScheduled(tid) }
        notifyStartEnteredOnce()
        if firstClose {
            if asyncCloseDelayMs == 0 {
                releaseDescriptorNow(atMs: now)
            } else {
                let targetMs = now &+ asyncCloseDelayMs
                clock.schedule(at: targetMs) { [weak self] in
                    self?.releaseDescriptorNow(atMs: targetMs)
                }
            }
        }
        if connectCont != nil && connectReq { clock.debugBeginWork() }
        connectCont?.resume(returning: .cancelled(connectStarted: true))
        if readWaiter != nil && readReq { clock.debugBeginWork() }
        readWaiter?.resume(returning: .failure(.cancelled))
        writeWaiter?(.failure(.cancelled))
    }

    func waitForDescriptorClosedForTest() async {
        await waitForDescriptorClosedImpl(reacquireWork: false)
    }

    private func waitForDescriptorClosedImpl(reacquireWork: Bool) async {
        await withCheckedContinuation { cont in
            let done = state.withLock { s -> Bool in
                if s.descriptorReleased { return true }
                s.closeReleaseWaiters.append((cont, reacquireWork))
                return false
            }
            if done {
                cont.resume()
            } else if reacquireWork {
                clock.debugEndWork()
            }
        }
    }

    func closeAndWaitForDescriptorClosed() async {
        close()
        await waitForDescriptorClosedImpl(reacquireWork: false)
    }

    func debugCloseAndWaitReacquiringWork() async {
        close()
        await waitForDescriptorClosedImpl(reacquireWork: true)
    }

    private func releaseDescriptorNow(atMs: UInt64) {
        let (didRelease, waiters) = state.withLock { s -> (Bool, [(cont: CheckedContinuation<Void, Never>, reacquireWork: Bool)]) in
            guard !s.descriptorReleased else { return (false, []) }
            s.descriptorReleased = true
            let w = s.closeReleaseWaiters
            s.closeReleaseWaiters.removeAll()
            return (true, w)
        }
        if didRelease {
            onFirstClose?(index, connectionID, atMs)
        }
        for w in waiters {
            if w.reacquireWork { clock.debugBeginWork() }
            w.cont.resume()
        }
    }

    private func markClosedInternally() {
        let now = clock.nowMs()
        let firstClose = state.withLock { s -> Bool in
            let wasClosed = s.closed
            s.closed = true
            return !wasClosed
        }
        if firstClose {
            releaseDescriptorNow(atMs: now)
        }
    }
}

/// Fake transport factory driven by `VirtualSignalingClock` that records open/close counts,
/// peak concurrent open sockets, and strict open/close ordering across every connect attempt.
final class VirtualNetworkTransport: SignalingTransportClientFactory, @unchecked Sendable {
    struct State {
        var openIDs: Set<UUID> = []
        var maxConcurrentOpen: Int = 0
        var pendingStarts: Int = 0
        var connections: [VirtualConnectConnection] = []
        var launchTimes: [UInt64] = []
        var lastMakeAttemptMs: UInt64?
        var events: [VirtualSocketEvent] = []
    }

    let clock: VirtualSignalingClock
    private let maker: @Sendable (
        _ index: Int,
        _ launchMs: UInt64,
        _ onStartEntered: @escaping @Sendable () -> Void,
        _ onFirstClose: @escaping @Sendable (Int, UUID, UInt64) -> Void
    ) throws -> VirtualConnectConnection
    private let state = LockedBox(State())

    var openCount: Int { state.value.openIDs.count }
    var maxConcurrentOpen: Int { state.value.maxConcurrentOpen }
    var pendingStarts: Int { state.value.pendingStarts }
    var connections: [VirtualConnectConnection] { state.value.connections }
    var launchTimes: [UInt64] { state.value.launchTimes }
    var lastMakeAttemptMs: UInt64? { state.value.lastMakeAttemptMs }
    var events: [VirtualSocketEvent] { state.value.events }
    var hasActiveCloseWaiter: Bool {
        let conns = state.withLock { $0.connections }
        return conns.contains { $0.hasActiveCloseReleaseWaiter }
    }
    var hasActiveIOWaiter: Bool {
        let conns = state.withLock { $0.connections }
        return conns.contains { $0.hasActiveIOWaiter }
    }
    var hasAwaitingTransition: Bool {
        let conns = state.withLock { $0.connections }
        return conns.contains { $0.isAwaitingTransition }
    }

    func debugWaitSnapshot() -> String {
        guard let snap = state.withLockIfAvailable({ s in
            (s.openIDs.count, s.maxConcurrentOpen, s.pendingStarts, s.connections, s.launchTimes)
        }) else {
            return "VTransport(<LOCK_HELD>)"
        }
        let (openCnt, maxOpen, pending, conns, launches) = snap
        let connSnaps = conns.map { $0.debugWaitSnapshot() }.joined(separator: "; ")
        return "VTransport(open=\(openCnt),maxOpen=\(maxOpen),pendingStarts=\(pending),launches=\(launches),conns=[\(connSnaps)])"
    }

    init(
        clock: VirtualSignalingClock,
        maker: @escaping @Sendable (
            _ index: Int,
            _ launchMs: UInt64,
            _ onStartEntered: @escaping @Sendable () -> Void,
            _ onFirstClose: @escaping @Sendable (Int, UUID, UInt64) -> Void
        ) throws -> VirtualConnectConnection
    ) {
        self.clock = clock
        self.maker = maker
    }

    func makeConnection(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        remoteAddress: String,
        port: UInt16
    ) throws -> any SignalingConnection {
        let now = clock.nowMs()
        let nextIndex = state.withLock { s -> Int in
            let idx = s.connections.count
            s.pendingStarts += 1
            s.lastMakeAttemptMs = now
            return idx
        }

        let onStartEntered: @Sendable () -> Void = { [weak self] in
            self?.state.withLock { s in
                if s.pendingStarts > 0 {
                    s.pendingStarts -= 1
                }
            }
        }
        let onFirstClose: @Sendable (Int, UUID, UInt64) -> Void = { [weak self] idx, id, closedAtMs in
            self?.state.withLock { s in
                s.openIDs.remove(id)
                s.events.append(.close(index: idx, atMs: closedAtMs, openCountAfter: s.openIDs.count))
            }
        }

        do {
            let conn = try maker(nextIndex, now, onStartEntered, onFirstClose)
            state.withLock { s in
                s.connections.append(conn)
                s.launchTimes.append(now)
                s.openIDs.insert(conn.connectionID)
                s.maxConcurrentOpen = max(s.maxConcurrentOpen, s.openIDs.count)
                s.events.append(.open(index: nextIndex, atMs: now, openCountAfter: s.openIDs.count))
            }
            return conn
        } catch {
            state.withLock { s in
                if s.pendingStarts > 0 {
                    s.pendingStarts -= 1
                }
            }
            throw error
        }
    }
}

// MARK: - Helpers

func bytesFromUUID(_ uuid: UUID) -> Data {
    let u = uuid.uuid
    return Data([u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15])
}

func uuidFromBytes(_ b: [UInt8]) -> UUID {
    UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
}

func makeFakeHelloFrame(deviceID: DeviceID = DeviceID(bytes: Array(0x40...0x4F))!) -> WireFrame {
    var body = Data([0x01])
    body.append(contentsOf: deviceID.bytes)
    body.append(Data(repeating: 0x80, count: 16))
    return WireFrame(type: .hello, body: body)
}

func makeFakeOfferFrame(session: UUID, sdp: Data, tagByte: UInt8 = 0xAA) -> WireFrame {
    var body = Data(capacity: 16 + 2 + sdp.count + 32)
    body.append(bytesFromUUID(session))
    body.append(UInt8((sdp.count >> 8) & 0xFF))
    body.append(UInt8(sdp.count & 0xFF))
    body.append(sdp)
    body.append(Data(repeating: tagByte, count: 32))
    return WireFrame(type: .offer, body: body)
}

/// Deterministic manual clock supporting `advance(byMs:)` and cancellable `sleep(untilMs:)` for
/// tests exercising real subprocesses/BSD sockets alongside virtual deadline control.
final class SleepSimulatingClock: SignalingClock, Sendable {
    private struct State {
        var nowMs: UInt64
        var waiters: [(id: UInt64, deadlineMs: UInt64, cont: CheckedContinuation<Void, Error>)] = []
        var nextID: UInt64 = 1
    }

    private let state: LockedBox<State>

    init(startMs: UInt64 = 1_000) {
        self.state = LockedBox(State(nowMs: startMs))
    }

    func nowMs() -> UInt64 {
        state.withLock { $0.nowMs }
    }

    func advance(byMs delta: UInt64) {
        let ready: [CheckedContinuation<Void, Error>] = state.withLock { s in
            s.nowMs &+= delta
            let due = s.waiters.filter { $0.deadlineMs <= s.nowMs }.map(\.cont)
            s.waiters.removeAll { $0.deadlineMs <= s.nowMs }
            return due
        }
        for cont in ready {
            cont.resume()
        }
    }

    func sleep(untilMs deadlineMs: UInt64) async throws {
        let waiterID = state.withLock { s -> UInt64 in
            let id = s.nextID
            s.nextID &+= 1
            return id
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let immediate: Result<Void, Error>? = state.withLock { s -> Result<Void, Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if s.nowMs >= deadlineMs { return .success(()) }
                    s.waiters.append((id: waiterID, deadlineMs: deadlineMs, cont: cont))
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }
        } onCancel: {
            let removed: CheckedContinuation<Void, Error>? = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard let idx = s.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return s.waiters.remove(at: idx).cont
            }
            removed?.resume(throwing: CancellationError())
        }
    }
}
