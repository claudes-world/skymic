// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

/// Monotonic millisecond clock shared between signalling transport waits and MicLinkCore exchanges
/// (`SessionInitiator`, `SessionResponder`, `PairingInitiator`, `PairingResponder`).
public protocol SignalingClock: Sendable {
    func nowMs() -> UInt64
    /// Suspends until `nowMs() >= deadlineMs`, or throws `CancellationError` if the current task is cancelled.
    func sleep(untilMs deadlineMs: UInt64) async throws
}

/// Default monotonic millisecond clock backed by `ContinuousClock`.
/// All default instances share a single process-wide monotonic origin so independently
/// constructed clients, codecs, and listeners always agree on absolute deadlines.
public struct ContinuousSignalingClock: SignalingClock {
    private static let processOrigin: ContinuousClock.Instant = ContinuousClock().now

    private let origin: ContinuousClock.Instant
    private let clock = ContinuousClock()

    public init() {
        self.origin = Self.processOrigin
    }

    public func nowMs() -> UInt64 {
        let elapsed = origin.duration(to: clock.now)
        let (seconds, attoseconds) = elapsed.components
        if seconds < 0 || (seconds == 0 && attoseconds <= 0) {
            return 0
        }
        return UInt64(seconds) &* 1_000 &+ UInt64(attoseconds / 1_000_000_000_000_000)
    }

    public func sleep(untilMs deadlineMs: UInt64) async throws {
        while let rem = remainingMs(until: deadlineMs) {
            try Task.checkCancellation()
            let target = clock.now.advanced(by: .milliseconds(Int64(clamping: rem)))
            try await clock.sleep(until: target, tolerance: .milliseconds(1))
        }
        try Task.checkCancellation()
    }
}

extension SignalingClock {
    public func sleep(untilMs deadlineMs: UInt64) async throws {
        while let rem = remainingMs(until: deadlineMs) {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(Int64(clamping: rem)), tolerance: .milliseconds(1))
        }
        try Task.checkCancellation()
    }

    /// Returns the positive milliseconds remaining until `deadlineMs`, or `nil` if already expired.
    public func remainingMs(until deadlineMs: UInt64) -> UInt64? {
        let now = nowMs()
        guard now < deadlineMs else { return nil }
        return deadlineMs - now
    }
}

/// Authenticated session offer extracted by the MicLinkCore byte codec from an `Offer` (`0x12`) frame.
/// SDP bytes are redacted in string descriptions.
public struct VerifiedOffer: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let peer: DeviceID
    public let revision: UUID
    public let session: UUID
    public let sdp: Data
    public let promotedFromPending: Bool
    public let invalidatedRevisions: [UUID]

    public init(
        peer: DeviceID,
        revision: UUID,
        session: UUID,
        sdp: Data,
        promotedFromPending: Bool = false,
        invalidatedRevisions: [UUID] = []
    ) {
        self.peer = peer
        self.revision = revision
        self.session = session
        self.sdp = sdp
        self.promotedFromPending = promotedFromPending
        self.invalidatedRevisions = invalidatedRevisions
    }

    public var description: String {
        "VerifiedOffer(session: \(session), revision: \(revision), sdpBytes: \(sdp.count), promoted: \(promotedFromPending))"
    }

    public var debugDescription: String { description }
}

/// Outbound client frame paired with the Core `FrameWait` (token + absolute monotonic deadlineMs)
/// governing the subsequent reply wait. A slow write never extends `wait.deadlineMs`.
public struct ClientOutboundFrame: Equatable, Sendable {
    public let frame: WireFrame
    public let wait: FrameWait

    public init(frame: WireFrame, wait: FrameWait) {
        self.frame = frame
        self.wait = wait
    }
}

/// Decision returned by a server-side pairing or session-Hello step on `CoreCredentialExecutor`.
/// Intentionally omits any Offer-holding case: every production Offer must go through `acceptOffer`.
public enum ServerStepAction: Equatable, Sendable {
    /// Send this frame to the peer and wait for the next frame under `wait` (token + absolute deadlineMs).
    case sendAndContinue(WireFrame, wait: FrameWait)
    /// Send this terminal frame and close the TCP stream.
    case sendAndClose(WireFrame)
    /// Exchange finished or rejected silently; close the TCP stream immediately.
    case close

    internal var asInternalFrameAction: ServerFrameAction {
        switch self {
        case .sendAndContinue(let frame, let wait):
            return .sendAndContinue(frame, wait: wait)
        case .sendAndClose(let frame):
            return .sendAndClose(frame)
        case .close:
            return .close
        }
    }
}

/// Internal decision returned by test-only/fallback server codecs after checking a received `WireFrame`.
internal enum ServerFrameAction: Equatable, Sendable {
    /// Send this frame to the peer and wait for the next frame under `wait` (token + absolute deadlineMs).
    case sendAndContinue(WireFrame, wait: FrameWait)
    /// Send this terminal frame and close the TCP stream.
    case sendAndClose(WireFrame)
    /// Hold the connection open under an offer ticket until the Receiver calls `reply(ticket:reply:)`.
    case holdOffer(VerifiedOffer)
    /// Exchange finished or rejected silently; close the TCP stream immediately.
    case close
}

/// Internal result of encoding a Receiver `Reply` for a held Offer ticket.
internal struct EncodedServerReply: Equatable, Sendable {
    /// Wire frame to transmit before closing (`nil` closes silently).
    let frame: WireFrame?
    /// `nil` when the requested `Reply` committed; non-nil when commit was rejected or downgraded.
    let commitFailure: SignalFailure?

    init(frame: WireFrame?, commitFailure: SignalFailure? = nil) {
        self.frame = frame
        self.commitFailure = commitFailure
    }
}

/// Internal per-connection server-side exchange codec protocol (production uses `CoreCredentialExecutor` directly).
internal protocol ServerSignalingExchange: Sendable {
    /// Validates and handles the next incoming frame in strict order, scoped to `waitToken` when replying to a `FrameWait`.
    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction
    /// Encodes a Receiver `Reply` for a held offer ticket, preserving both the wire frame and actual commit outcome.
    func encodeReply(_ reply: Reply) async -> EncodedServerReply
    /// Called when the active Core `FrameWait` deadline expires.
    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async
    /// Called if the TCP stream fails, violates frame bounds, or is cancelled mid-exchange.
    func abort(waitToken: UInt64?, reason: SignalFailure) async
}

/// Internal entry-point codec protocol used by `SignalingListener` (public listener construction requires
/// `CoreCredentialExecutor` / `CoreServerSignalingCodec`; fallback codecs are internal test facilities only).
internal protocol SignalingServerCodec: Sendable {
    /// Creates a per-connection exchange handler for `connectionID`, `boundary`, and first frame type (`0x01` or `0x10`).
    /// `closeConnection` immediately terminates the underlying TCP stream when Core emits a close action
    /// (for example on code cancellation, regeneration, expiry, or forget).
    /// Returning `nil` closes the connection silently.
    func makeExchange(
        connectionID: UUID,
        boundary: LinkBoundary,
        firstFrameType: UInt8,
        closeConnection: @escaping @Sendable () -> Void
    ) async -> (any ServerSignalingExchange)?
}

/// Two-phase client-side session codec protocol used by `SignalingClient` (open through Challenge, then negotiate Offer/Answer).
public protocol SignalingClientSessionCodec: Sendable {
    func encodeHello() async -> Result<ClientOutboundFrame, SignalFailure>
    func verifyChallenge(_ frame: WireFrame, waitToken: UInt64) async -> Result<Void, SignalFailure>
    func encodeOffer(session: UUID, sdp: Data) async -> Result<ClientOutboundFrame, SignalFailure>
    func verifyOfferReply(_ frame: WireFrame, waitToken: UInt64) async -> Result<Data, SignalFailure>
    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async
}

/// Failure reason when a client-side wire-protocol pairing exchange fails before committing local credentials.
public enum PairingClientFailure: Error, Equatable, Sendable {
    /// Server sent advisory `PairReject` (`0x0F`).
    case rejected(PairRejectReason)
    /// Local `PairingStore` write failed; previous credential remains intact.
    case storageFailed
    /// Constant-time tag verification failed.
    case badTag
    /// Peer ephemeral X25519 key produced an invalid or all-zero shared secret.
    case invalidKey
    /// Wire framing, encoding, or message order error.
    case malformed
    /// Frame wait or overall pairing deadline expired before local commit.
    case timeout
    /// Transport unavailable or closed before local commit.
    case unavailable
    /// Pairing exchange was cancelled before local commit.
    case cancelled
    /// Confirmed Tailscale destination or local interface boundary check failed.
    case boundaryViolation
}

/// Step decision returned by a client-side pairing codec after verifying a server frame.
public enum ClientPairingAction: Equatable, Sendable {
    /// Send this frame (`0x03` PairConfirmI) and wait for the next server frame under `wait`.
    case sendAndContinue(WireFrame, wait: FrameWait)
    /// Local credential committed atomically at `revision`. Attempt to send terminal `PairDone` (`0x05`) and close.
    case commitAndSendPairDone(revision: UUID, frame: WireFrame)
    /// Pairing failed before local commit (distinguishes advisory rejection, storage failure, and crypto/wire errors).
    case failed(PairingClientFailure)
}

/// Client-side pairing codec protocol used by `SignalingClient` to drive a wire-protocol pairing exchange.
public protocol SignalingClientPairingCodec: Sendable {
    func encodePairInit() async -> Result<ClientOutboundFrame, SignalFailure>
    func handleServerFrame(_ frame: WireFrame, waitToken: UInt64) async -> ClientPairingAction
    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async
}
