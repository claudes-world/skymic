// SPDX-License-Identifier: MIT

import Foundation

/// Named timers (monotonic milliseconds) and wire protocol limits.
/// All sender and receiver timing constants live here.
public enum Timing: Sendable {
    // MARK: - Encoding, pairing, session, and control limits

    public static let minFrameLength: Int = 1
    public static let maxFrameLength: Int = 65_536
    public static let deviceIDBytes: Int = 16
    public static let sessionIDBytes: Int = 16
    public static let nonceBytes: Int = 16
    public static let ephemeralKeyBytes: Int = 32
    public static let pairingKeyBytes: Int = 32
    public static let tagBytes: Int = 32
    public static let pairingCodeLength: Int = 12
    public static let minNameBytes: Int = 1
    public static let maxNameBytes: Int = 64
    public static let minSDPBytes: Int = 1
    public static let maxSDPBytes: Int = 65_485
    public static let maxControlMessageBytes: Int = 512

    public static let defaultPort: UInt16 = 47_611
    public static let minPort: UInt16 = 1
    public static let maxPort: UInt16 = 65_535

    public static let maxPendingConnections: Int = 8
    /// Per-source pending connection cap (4) accommodates up to 3 staggered parallel connects.
    public static let maxPendingConnectionsPerSource: Int = 4
    public static let maxConcurrentPairingExchanges: Int = 1
    public static let maxPairingFailuresPerSource: Int = 5
    public static let maxPairingFailuresTotal: Int = 20

    public static let frameWaitTimeoutMs: UInt64 = 5_000
    public static let pairingCodeLifetimeMs: UInt64 = 600_000
    public static let pendingCredentialLifetimeMs: UInt64 = 600_000

    // MARK: - Sender timers and limits

    /// Whole open step (sliding window of up to 3 open TCP connects,
    /// starting a new one every 400 ms except in the last 400 ms, plus Challenge) has 3000 ms.
    public static let senderOpenTimeoutMs: UInt64 = 3_000
    public static let senderConnectStaggerMs: UInt64 = 400
    public static let senderMaxParallelConnects: Int = 3
    public static let senderNegotiationTimeoutMs: UInt64 = 2_500
    public static let senderVerifyTimeoutMs: UInt64 = 3_000
    public static let senderRetryDelayMs: UInt64 = 500
    public static let senderAdvisoryRetryDelayMs: UInt64 = 5_000
    public static let senderRefusalHaltCount: Int = 3
    public static let senderRefusalHaltSpanMs: UInt64 = 15_000
    public static let senderSnapshotIntervalMs: UInt64 = 1_000
    /// `sending` indicator audio freshness window (1.5 s), distinct from the 3 s recovery watchdogs.
    public static let senderSendingIndicatorMaxAudioAgeMs: UInt64 = 1_500

    /// All three iPad recovery watchdogs use 3000 ms to avoid needless reconnects on lossy high-RTT paths.
    public static let senderReportDeadlineMs: UInt64 = 3_000
    public static let senderAudioDeadlineMs: UInt64 = 3_000
    public static let senderEchoedSnapshotMaxAgeMs: UInt64 = 3_000

    // MARK: - Receiver timers and limits

    public static let receiverRecheckIntervalMs: UInt64 = 30_000
    public static let receiverAnswerTimeoutMs: UInt64 = 2_000
    public static let receiverVerifyTimeoutMs: UInt64 = 5_000
    public static let receiverHealthIntervalMs: UInt64 = 500
    public static let receiverSenderDeadlineMs: UInt64 = 3_000
    /// Mac audio deadline stays at 1500 ms.
    public static let receiverAudioDeadlineMs: UInt64 = 1_500
    public static let receiverDropTimeoutMs: UInt64 = 60_000
    public static let receiverOutputRetryDelayMs: UInt64 = 2_000
    public static let receiverOutputStopDelayMs: UInt64 = 5_000
    public static let receiverRaceHealthAckMaxAgeMs: UInt64 = 1_500
    public static let receiverSnapshotMaxAgeMs: UInt64 = 3_000
    /// time the Mac waits for the iPad's `state` snapshot to confirm a remote mute request.
    public static let receiverMuteConfirmTimeoutMs: UInt64 = 3_000
    /// maximum pipeline drain grace after confirming mute before arriving sound marks mute unknown.
    public static let receiverMutedAudioGraceMs: UInt64 = 250
}
