// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

// MARK: - Seeded PRNG (SplitMix64)

struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextDouble() -> Double {
        Double(nextUInt64() >> 11) / Double(1 << 53)
    }

    mutating func nextInt(in range: ClosedRange<UInt64>) -> UInt64 {
        let span = range.upperBound - range.lowerBound + 1
        return range.lowerBound + (nextUInt64() % span)
    }
}

// MARK: - Binary Min-Heap Priority Queue

private struct MinHeap<Element> {
    private var storage: [Element] = []
    private let areInIncreasingOrder: (Element, Element) -> Bool

    init(by areInIncreasingOrder: @escaping (Element, Element) -> Bool) {
        self.areInIncreasingOrder = areInIncreasingOrder
    }

    var isEmpty: Bool { storage.isEmpty }
    var count: Int { storage.count }

    mutating func push(_ element: Element) {
        storage.append(element)
        siftUp(storage.count - 1)
    }

    mutating func pop() -> Element? {
        guard !storage.isEmpty else { return nil }
        if storage.count == 1 { return storage.removeLast() }
        storage.swapAt(0, storage.count - 1)
        let top = storage.removeLast()
        siftDown(0)
        return top
    }

    private mutating func siftUp(_ index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            if areInIncreasingOrder(storage[child], storage[parent]) {
                storage.swapAt(child, parent)
                child = parent
            } else {
                break
            }
        }
    }

    private mutating func siftDown(_ index: Int) {
        var parent = index
        let count = storage.count
        while true {
            let left = 2 * parent + 1
            let right = left + 1
            var smallest = parent
            if left < count && areInIncreasingOrder(storage[left], storage[smallest]) {
                smallest = left
            }
            if right < count && areInIncreasingOrder(storage[right], storage[smallest]) {
                smallest = right
            }
            if smallest == parent { break }
            storage.swapAt(parent, smallest)
            parent = smallest
        }
    }
}

// MARK: - Two-Machine Virtual-Clock Network Simulator

struct BlackoutWindow {
    let startMs: UInt64
    /// Physical network restoration time (measurement origin for recovery).
    let networkReturnMs: UInt64
    /// Delay after physical network return before Tailscale tunnel carries signalling and media again.
    let tunnelReturnDelayMs: UInt64

    var tunnelReturnMs: UInt64 { networkReturnMs + tunnelReturnDelayMs }

    init(startMs: UInt64, networkReturnMs: UInt64, tunnelReturnDelayMs: UInt64 = 0) {
        self.startMs = startMs
        self.networkReturnMs = networkReturnMs
        self.tunnelReturnDelayMs = tunnelReturnDelayMs
    }
}

enum AnswerDropMode {
    case silentWireDrop
    case tcpWriteFailure
}

/// Callback order between `.channelOpen` and positive `.transport(dtlsConnected: true, selected: boundary)` on Sender.
enum SenderCallbackOrder: Equatable, Sendable {
    case transportBeforeChannelOpen
    /// Delivers `.channelOpen` to Sender BEFORE any positive `dtlsConnected: true` transport observation,
    /// delaying the positive transport verification callback by `transportDelayMs`.
    case channelOpenBeforeTransport(transportDelayMs: UInt64)
}

enum SenderApplyOutcome: Equatable, Sendable {
    case success
    case failure(SignalFailure)
}

/// Controls when Sender's `.applied(...)` callback fires relative to ICE/DTLS/channel/control callbacks.
enum SenderApplySchedule: Equatable, Sendable {
    /// Default schedule: `.applied(.success)` completes in 5...15 ms before ICE starts.
    case completeBeforeICE
    /// Starts ICE immediately (+1 ms) while delaying Sender's `.applied(...)` completion by `applyDelayMs`,
    /// allowing `.channelOpen`, transport, and controls (including `health` / `bye("revoked")`) to arrive
    /// while Sender is still in `.applying`.
    /// If `closeAfterChannelOpenMs` is set, injects an intervening `.closed(closeFailure)` on Sender
    /// `closeAfterChannelOpenMs` after `.channelOpen` (before `.applied(...)` completes).
    /// When `oneShot` is true, subsequent attempts revert to `.completeBeforeICE`.
    case concurrentWithICE(
        applyDelayMs: UInt64,
        outcome: SenderApplyOutcome = .success,
        closeAfterChannelOpenMs: UInt64? = nil,
        closeFailure: SignalFailure = .unavailable,
        oneShot: Bool = false
    )
}

enum HandshakeLeg: Hashable {
    case tcpSyn
    case tcpSynAck
    case hello
    case challenge
    case offer
    case answer
    case iceRequest
    case iceResponse
    case dtlsFlight1
    case dtlsFlight2
    case dtlsFlight3
    case dtlsFlight4
    case pairVerifyRequest
    case pairVerifyResponse
}

struct PlayoutConfig {
    /// Nominal Opus audio frame duration (matches 20 ms RTP cadence).
    var frameDurationMs: UInt64 = 20
    /// Minimum steady-state NetEq jitter-buffer depth (1 Opus 20 ms frame).
    var baseJitterBufferMs: UInt64 = 20
    /// Multiplier applied to configured network jitter for jitter-buffer target depth.
    var jitterTargetMultiplier: UInt64 = 2
    /// Initial priming delay applied to the stream presentation timeline on a freshly routed/switched stream.
    var initialPrimeMs: UInt64 = 20
    /// Opus 20 ms frame encode delay on sender before wire transmission.
    var opusEncodeMs: UInt64 = 2
    /// Opus 20 ms frame decode delay on receiver.
    var opusDecodeMs: UInt64 = 2
    /// AUHAL / FineAudioBuffer periodic output pull cadence.
    var outputPullIntervalMs: UInt64 = 10
    /// BlackHole AUHAL device output buffer at 480 frames.
    var deviceOutputBufferMs: UInt64 = 14
    /// Test-only fault injection to simulate a completely broken playout stage.
    var dropAllPlayoutOutput: Bool = false
    /// Test-only fault injection to drop frames captured strictly after `cutoffMs` while allowing
    /// already in-flight frames (`createdAtMs <= cutoffMs`) to exit playout normally.
    var dropFramesCreatedAfterMs: UInt64? = nil
}

/// O(1)-memory silence tracker that measures from the start of an established observation window
/// through its end, including leading silence, inter-marker gaps, trailing silence, and full-window
/// silence when zero markers were produced.
struct StreamSilenceTracker {
    let silenceThresholdMs: UInt64
    private(set) var windowStartMs: UInt64?
    private(set) var firstMarkerMs: UInt64?
    private(set) var lastMarkerMs: UInt64?
    private(set) var markerCount: UInt64 = 0
    private(set) var maxInterMarkerGapMs: UInt64 = 0
    private(set) var interMarkerSilences: [UInt64] = []

    init(silenceThresholdMs: UInt64 = 1_000) {
        self.silenceThresholdMs = silenceThresholdMs
    }

    mutating func beginWindowIfNeeded(at timeMs: UInt64) {
        if windowStartMs == nil {
            windowStartMs = timeMs
        }
    }

    mutating func recordMarker(at timeMs: UInt64) {
        beginWindowIfNeeded(at: timeMs)
        markerCount &+= 1
        if firstMarkerMs == nil {
            firstMarkerMs = timeMs
        }
        if let prev = lastMarkerMs, timeMs > prev {
            let gap = timeMs - prev
            maxInterMarkerGapMs = max(maxInterMarkerGapMs, gap)
            if gap > silenceThresholdMs {
                interMarkerSilences.append(gap)
            }
        }
        lastMarkerMs = timeMs
    }

    struct Summary {
        let windowStartMs: UInt64
        let windowEndMs: UInt64
        let observedMs: UInt64
        let markerCount: UInt64
        let longestGapMs: UInt64
        let silencesOverThresholdMs: [UInt64]
    }

    func summarize(defaultStartMs: UInt64 = 0, through endMs: UInt64) -> Summary {
        let start = windowStartMs ?? defaultStartMs
        let observed = endMs >= start ? (endMs - start) : 0
        if markerCount == 0 {
            let silences: [UInt64] = observed > silenceThresholdMs ? [observed] : []
            return Summary(
                windowStartMs: start,
                windowEndMs: endMs,
                observedMs: observed,
                markerCount: 0,
                longestGapMs: observed,
                silencesOverThresholdMs: silences
            )
        }

        var silences = interMarkerSilences
        var longest = maxInterMarkerGapMs

        if let first = firstMarkerMs, first > start {
            let leading = first - start
            longest = max(longest, leading)
            if leading > silenceThresholdMs {
                silences.append(leading)
            }
        }
        if let last = lastMarkerMs, endMs > last {
            let trailing = endMs - last
            longest = max(longest, trailing)
            if trailing > silenceThresholdMs {
                silences.append(trailing)
            }
        }
        return Summary(
            windowStartMs: start,
            windowEndMs: endMs,
            observedMs: observed,
            markerCount: markerCount,
            longestGapMs: longest,
            silencesOverThresholdMs: silences
        )
    }
}

struct ControlChannelConfig {
    /// WebRTC dcSCTP defaults (net/dcsctp/public/dcsctp_options.h & RFC 4960).
    var rtoInitialMs: UInt64 = 500
    var rtoMinMs: UInt64 = 400
    var rtoMaxMs: UInt64 = 60_000
    /// Minimum RTT variance floor covering 200 ms delayed-ACK timeout + 20 ms margin.
    var minRttVarianceMs: UInt64 = 220
    /// Peer delayed SACK timer (RFC 4960 §6.2 / dcSCTP delayed_ack_max_timeout).
    var delayedAckMaxMs: UInt64 = 200
    /// RFC 4960 §7.2.4 fast retransmit gap-report threshold.
    var fastRetransmitGapThreshold: Int = 3
    var enableFastRetransmit: Bool = true
    /// Optional fixed base RTO for deterministic consecutive-loss scenario tests (nil = dynamic dcSCTP RTT estimator).
    var fixedBaseRtoMs: UInt64? = nil
}

struct CtlDropKey: Hashable {
    let senderToReceiver: Bool
    let messageIndex: Int
}

struct AsymmetricFaults {
    var dropSenderToReceiverAll: Bool = false
    var dropReceiverToSenderAll: Bool = false
    var dropSenderToReceiverCtl: Bool = false
    var dropReceiverToSenderCtl: Bool = false
    var dropAudioRTP: Bool = false
}

struct NetworkConfig {
    var oneWayDelayMs: UInt64 = 25
    var jitterMs: UInt64 = 5
    var lossRate: Double = 0.0
    var blackouts: [BlackoutWindow] = []
    var dropNextAnswers: Int = 0
    var answerDropMode: AnswerDropMode = .silentWireDrop
    /// Deterministic per-leg packet drop counts (decremented on each transmit of that leg).
    var dropNextLegPackets: [HandshakeLeg: Int] = [:]
    /// Deterministic per-message control-channel drop counts (decremented on each wire transmit).
    var dropCtlTransmissions: [CtlDropKey: Int] = [:]
    var ctl: ControlChannelConfig = ControlChannelConfig()
    var playout: PlayoutConfig = PlayoutConfig()
    /// staggered parallel TCP connects per open attempt (signalling client behavior).
    var maxParallelConnects: Int = Timing.senderMaxParallelConnects
    var connectStaggerMs: UInt64 = Timing.senderConnectStaggerMs
    /// Test-only TCP connection refusal injection (simulates ECONNREFUSED / TCP RST on SYN).
    var refuseNextTcpConnects: Int = 0
    var refuseAllTcpConnects: Bool = false
    /// Callback delivery order on Sender.
    var senderCallbackOrder: SenderCallbackOrder = .transportBeforeChannelOpen
    /// Schedule for Sender `.applied(...)` relative to ICE/channel/control callbacks.
    var senderApplySchedule: SenderApplySchedule = .completeBeforeICE
    /// When false, skips storing per-packet timestamp arrays (used in multi-hour endurance runs).
    var recordPacketTimelines: Bool = true
}

typealias TwoMachineSimulator = TwoMachineSimulatorBase<SenderMachine, ReceiverMachine>

final class TwoMachineSimulatorBase<S: InspectableSender, R: InspectableReceiver> {
    enum Side {
        case sender
        case receiver
    }

    private enum SimEventKind {
        case timer(side: Side, epoch: UInt64, alarm: Alarm)
        case senderEvent(Event)
        case receiverEvent(Event)
        case rtpTick(senderLinkID: UUID)
        case custom(() -> Void)
    }

    private struct ScheduledItem {
        let timeMs: UInt64
        let priority: Int // 0 = timer (due deadlines processed before later events), 1 = other
        let tieBreaker: UInt64
        let kind: SimEventKind
    }

    private struct SctpChunk {
        let index: Int
        let control: Control
        let firstSentAtMs: UInt64
        var lastSentAtMs: UInt64
        var retransmitted: Bool = false
        var gapReports: Int = 0
        var acknowledgedByGap: Bool = false
    }

    private struct SctpDirectionState {
        // Sender-side state
        var sent: [Control] = []
        var unacked: [Int: SctpChunk] = [:]
        var cumAckedUpTo: Int = -1
        var srttMs: UInt64 = 0
        var rttvarMs: UInt64 = 0
        var baseRtoMs: UInt64
        var currentRtoMs: UInt64
        var t3Armed: Bool = false
        var t3Generation: UInt64 = 0

        // Receiver-side state (head-of-line ordered delivery + delayed SACK)
        var received: [Int: Control] = [:]
        var nextDeliverIndex: Int = 0
        var unackedReceivedCount: Int = 0
        var delayedSackArmed: Bool = false
        var delayedSackGeneration: UInt64 = 0

        init(initialRtoMs: UInt64) {
            self.baseRtoMs = initialRtoMs
            self.currentRtoMs = initialRtoMs
        }
    }

    private struct LinkPair {
        let senderLinkID: UUID
        let senderEpoch: UInt64
        var receiverLinkID: UUID?
        var receiverEpoch: UInt64
        var session: UUID?
        var ticket: UUID?
        var revision: UUID
        var senderOpen = true
        var receiverOpen = false
        var senderGatedOpen = false

        struct TcpConnectAttempt {
            let index: Int
            var open: Bool = true
            var refused: Bool = false
            var evicted: Bool = false
            var synRetries: Int = 0
            var synSentAtMs: UInt64 = 0
        }

        // Separate handshake leg progress & per-connection TCP RTT estimator.
        var tcpConnected = false
        var openReportedFailure = false
        var tcpConnects: [Int: TcpConnectAttempt] = [:]
        var winningTcpConnectIndex: Int?
        var tcpConnectsStarted: Int = 0
        var tcpConnectsClosedOnWin: Int = 0
        var tcpConnectsEvicted: Int = 0
        var tcpConnectsRefused: Int = 0
        var tcpConnectStartOffsetsMs: [UInt64] = []
        var openStartedAtMs: UInt64 = 0
        var firstSynSentAtMs: UInt64?
        var winningSynSentAtMs: UInt64?
        var winningSynActualSendMs: UInt64?
        var tcpConnectedAtMs: UInt64?
        var openedAtMs: UInt64?
        var tcpSrttMs: UInt64 = 0
        var tcpRttvarMs: UInt64 = 0
        var helloReceivedAtMac = false
        var helloRetries: Int = 0
        var helloSentAtMs: UInt64 = 0
        var challengeReceivedAtIPad = false
        var challengeRetries: Int = 0
        var offerReceivedAtMac = false
        var offerRetries: Int = 0
        var replyReceivedAtIPad = false
        var replyRetries: Int = 0
        var receiverICEConnected = false
        var iceEstablished = false
        var iceRetries: Int = 0
        var dtlsFlight1Recorded = false
        var dtlsFlight2Received = false
        var dtlsF1Retries: Int = 0
        var dtlsCompletedAtMac = false
        var dtlsCompletedAtIPad = false
        var dtlsF3Retries: Int = 0
        var pairVerifiedAtMac = false
        var pairVerifiedAtIPad = false
        var pairVerifyRetries: Int = 0

        var senderCtlOpen = false
        var receiverCtlOpen = false
        var receiverRx: UInt64 = 0
        /// Simulates a permanently broken UDP/NAT path on this link (e.g., dead incumbent after outage).
        var mediaPathDead = false
        /// Controls received over SCTP on Sender before local `.channelOpen` was published.
        var pendingBeforeSenderCtlOpen: [(index: Int, control: Control)] = []
        /// Authenticated post-`.channelOpen` controls observed arriving on Sender while in `.applying`.
        var applyingBufferedControls: [(control: Control, receivedAtMs: UInt64, epoch: UInt64, revision: UUID)] = []
        /// Optional intervening `.closed(...)` scheduled after `.channelOpen` while Sender is still `.applying`.
        var applyingCloseAfterChannelOpen: (delayMs: UInt64, failure: SignalFailure)? = nil

        // Authentic RFC 4960 / WebRTC dcSCTP reliable ordered control transport in both directions.
        var s2r: SctpDirectionState
        var r2s: SctpDirectionState

        init(
            senderLinkID: UUID,
            senderEpoch: UInt64,
            receiverLinkID: UUID?,
            receiverEpoch: UInt64,
            session: UUID?,
            ticket: UUID?,
            revision: UUID,
            initialCtlRtoMs: UInt64
        ) {
            self.senderLinkID = senderLinkID
            self.senderEpoch = senderEpoch
            self.receiverLinkID = receiverLinkID
            self.receiverEpoch = receiverEpoch
            self.session = session
            self.ticket = ticket
            self.revision = revision
            self.s2r = SctpDirectionState(initialRtoMs: initialCtlRtoMs)
            self.r2s = SctpDirectionState(initialRtoMs: initialCtlRtoMs)
        }
    }

    var sender: S
    var receiver: R
    var config: NetworkConfig
    var faults = AsymmetricFaults()
    var nowMs: UInt64 = 0

    private(set) var senderInvariantChecker = SenderInvariantChecker()
    private(set) var receiverInvariantChecker = ReceiverInvariantChecker()
    private(set) var firstInvariantViolation: String?
    private(set) var invariantViolationCount: Int = 0
    /// Cross-machine Invariant (b) anchor when Mac is not selecting Sender's healthy active link,
    /// explicitly accounting for legitimate in-flight `health(selected: true)` reports sent earlier
    /// while Mac was still selected.
    private var senderHealthyWhileMacUnselectedAnchorMs: UInt64?
    private(set) var maxSenderHealthyWhileMacUnselectedMs: UInt64 = 0
    private(set) var maxSenderHealthyPastQualifyingReportMs: UInt64 = 0
    private(set) var maxSenderHealthyPastQualifyingAudioMs: UInt64 = 0
    private(set) var inFlightSelectedHealthDeliveriesWhileMacUnselected: Int = 0
    var enableMachineInvariantChecks: Bool = true

    private var rng: SeededRNG
    private let uuids = DeterministicUUIDs()
    private var queue: MinHeap<ScheduledItem>
    private var nextTieBreaker: UInt64 = 1

    private var linksBySenderID: [UUID: LinkPair] = [:]
    private var senderIDByReceiverID: [UUID: UUID] = [:]
    private var cancelledAlarms: Set<String> = []

    // Invariant tracking.
    private var activeRoutes: Set<UUID> = []
    private(set) var maxSimultaneousRoutes: Int = 0
    private(set) var audioBeforeVerificationViolations: Int = 0
    private(set) var routeInvariantViolations: Int = 0
    private(set) var totalReconnectAttemptsAfterInitialConnect: Int = 0
    private(set) var needlessRecoveryEntries: Int = 0
    private var wasSeeking: Bool = false
    struct RoutedPacketRecord {
        let arrivalMs: UInt64
        let linkID: UUID
        let routeGeneration: UInt64
        let markerID: UInt64
        let createdAtMs: UInt64
    }

    struct AudibleMarkerRecord {
        let audibleMs: UInt64
        let linkID: UUID
        let routeGeneration: UInt64
        let markerID: UInt64
        let createdAtMs: UInt64
    }

    struct RouteGenerationKey: Hashable, Sendable {
        let linkID: UUID
        let routeGeneration: UInt64
    }

    struct SenderHealthDeliveryRecord {
        let timeMs: UInt64
        let senderLinkID: UUID
        let messageIndex: Int
        let seq: UInt64
        let wasQualifyingRenewal: Bool
    }

    struct SenderWatchdogExpiryRecord {
        let timeMs: UInt64
        let linkID: UUID
        let kind: TimerKind
        let initiatedRecovery: Bool
    }

    private(set) var initialConnectedAtMs: UInt64?
    private(set) var totalSenderAudioRTPSent: UInt64 = 0
    private(set) var totalRoutedAudioPackets: UInt64 = 0
    private(set) var totalAudibleAudioMarkers: UInt64 = 0
    private(set) var currentRouteGeneration: UInt64 = 0
    private var postHealOriginMs: UInt64?
    private(set) var postHealAudibleMarkersByRoute: [RouteGenerationKey: UInt64] = [:]
    private(set) var playoutOrderViolations: Int = 0
    private(set) var routedPacketArrivals: [RoutedPacketRecord] = []
    private(set) var audibleMarkerExits: [AudibleMarkerRecord] = []
    private(set) var handshakeLegCompletions: [(leg: HandshakeLeg, timeMs: UInt64, senderLinkID: UUID)] = []
    private(set) var handshakeLegRetransmissions: [HandshakeLeg: Int] = [:]
    private(set) var senderHealthDeliveryLog: [SenderHealthDeliveryRecord] = []
    private(set) var senderWatchdogExpiries: [SenderWatchdogExpiryRecord] = []
    private(set) var receiverStateDeliveryLog: [(timeMs: UInt64, messageIndex: Int, seq: UInt64)] = []
    private(set) var receiverStallCount: Int = 0
    private(set) var receiverControlDelayedCount: Int = 0
    private var receiverWasStalled: Bool = false
    private var receiverWasControlDelayed: Bool = false
    private var receiverPendingTcpConnects: Set<String> = []
    private(set) var maxObservedPendingConnections: Int = 0
    private(set) var maxObservedConcurrentClientConnects: Int = 0
    private(set) var totalTcpConnectsStarted: Int = 0
    private(set) var totalTcpConnectsClosedOnWin: Int = 0
    private(set) var totalTcpConnectsEvicted: Int = 0
    private(set) var totalTcpConnectsRefused: Int = 0
    private(set) var openRefusalReports: [(timeMs: UInt64, senderLinkID: UUID, refusedCount: Int)] = []
    /// Actual authenticated `bye("revoked")` deliveries observed reaching Sender on a live current-epoch link
    /// (either already committed, or buffered during `.applying` and made effective upon `.applied(.success)`).
    private(set) var deliveredAuthenticatedRevokedByeCount: Int = 0
    /// Authenticated `bye("revoked")` receipts observed arriving while Sender was still in `.applying`.
    private(set) var observedApplyingRevokedByeReceiptCount: Int = 0
    /// Applying-time `bye("revoked")` receipts that became effective revocations upon `.applied(.success)`.
    private(set) var effectiveApplyingRevokedByeCount: Int = 0
    /// Applying-time `bye("revoked")` receipts discarded due to `.applied(.failure)`, boundary mismatch, or intervening closure.
    private(set) var discardedApplyingRevokedByeCount: Int = 0
    /// Early authenticated `health` reports observed arriving on Sender while still in `.applying`.
    struct ApplyingHealthReceipt: Equatable {
        let linkID: UUID
        let seq: UInt64
        let ack: UInt64
        let rx: UInt64
        let selected: Bool
        let output: Bool
        let receivedAtMs: UInt64
    }
    struct CommittedApplyingSnapshot: Equatable {
        let timeMs: UInt64
        let linkID: UUID
        let seen: UInt64
        let ack: UInt64
        let rx: UInt64
        let chosen: Bool
        let output: Bool
        let lastReport: UInt64?
        let firstSentStateAck: UInt64?
    }
    private(set) var observedApplyingHealthReceipts: [ApplyingHealthReceipt] = []
    /// Sender slot fields captured immediately when `.applied(.success(()))` returns — before any later report arrives.
    private(set) var lastCommittedApplyingSnapshot: CommittedApplyingSnapshot? = nil
    private(set) var firstAuthenticatedRevokedByeDeliveredAtMs: UInt64?
    private(set) var senderHaltedAtMs: UInt64?

    // O(1)-memory Mac silence tracking (works even when recordPacketTimelines == false).
    private var hasEverRouted: Bool = false
    private var routeDetachedAtMs: UInt64?
    private(set) var routeDetachDurationsMs: [UInt64] = []
    private var audibleSilenceTracker = StreamSilenceTracker(silenceThresholdMs: 1_000)
    private var routedSilenceTracker = StreamSilenceTracker(silenceThresholdMs: 1_000)

    func audibleSilenceSummary(through endMs: UInt64) -> StreamSilenceTracker.Summary {
        audibleSilenceTracker.summarize(defaultStartMs: initialConnectedAtMs ?? 0, through: endMs)
    }

    func routedSilenceSummary(through endMs: UInt64) -> StreamSilenceTracker.Summary {
        routedSilenceTracker.summarize(defaultStartMs: initialConnectedAtMs ?? 0, through: endMs)
    }

    func audibleSilencesOver1s(through endMs: UInt64) -> [UInt64] {
        audibleSilenceSummary(through: endMs).silencesOverThresholdMs
    }

    func routedSilencesOver1s(through endMs: UInt64) -> [UInt64] {
        routedSilenceSummary(through: endMs).silencesOverThresholdMs
    }

    func routeDetaches(through endMs: UInt64) -> [UInt64] {
        var result = routeDetachDurationsMs
        if let detachedAt = routeDetachedAtMs, endMs >= detachedAt {
            result.append(endMs - detachedAt)
        }
        return result
    }

    func linkStats(forReceiverLinkID rID: UUID) -> (
        openStartedAtMs: UInt64,
        firstSynSentAtMs: UInt64?,
        winningSynSentAtMs: UInt64?,
        winningSynActualSendMs: UInt64?,
        tcpConnectedAtMs: UInt64?,
        openedAtMs: UInt64?,
        winningConnectIndex: Int?,
        tcpConnectsStarted: Int,
        tcpConnectsClosedOnWin: Int,
        tcpConnectsEvicted: Int,
        tcpConnectsRefused: Int,
        tcpConnectStartOffsetsMs: [UInt64]
    )? {
        guard let sID = senderIDByReceiverID[rID], let pair = linksBySenderID[sID] else { return nil }
        return (
            pair.openStartedAtMs,
            pair.firstSynSentAtMs,
            pair.winningSynSentAtMs,
            pair.winningSynActualSendMs,
            pair.tcpConnectedAtMs,
            pair.openedAtMs,
            pair.winningTcpConnectIndex,
            pair.tcpConnectsStarted,
            pair.tcpConnectsClosedOnWin,
            pair.tcpConnectsEvicted,
            pair.tcpConnectsRefused,
            pair.tcpConnectStartOffsetsMs
        )
    }

    func senderLinkOpenStats(forSenderLinkID sID: UUID) -> (
        openStartedAtMs: UInt64,
        tcpConnectsStarted: Int,
        tcpConnectsEvicted: Int,
        tcpConnectsRefused: Int,
        tcpConnectStartOffsetsMs: [UInt64]
    )? {
        guard let pair = linksBySenderID[sID] else { return nil }
        return (
            pair.openStartedAtMs,
            pair.tcpConnectsStarted,
            pair.tcpConnectsEvicted,
            pair.tcpConnectsRefused,
            pair.tcpConnectStartOffsetsMs
        )
    }

    private func pendingTcpKey(senderLinkID: UUID, connectIndex: Int) -> String {
        "\(senderLinkID.uuidString)-\(connectIndex)"
    }

    private struct QueuedPlayoutFrame {
        let markerID: UInt64
        let createdAtMs: UInt64
        let decodeReadyMs: UInt64
        let targetPullMs: UInt64
    }

    // Sender audio marker counter & ordered per-route receiver playout stage state.
    private var nextAudioMarkerID: UInt64 = 1
    private var playoutLinkID: UUID?
    private var playoutGeneration: UInt64 = 0
    private var outputGeneration: UInt64 = 0
    private var outputPullPhaseMs: UInt64 = 0
    private var playoutStreamBaseCreatedAtMs: UInt64?
    private var playoutStreamBasePullMs: UInt64?
    private var playoutQueue: [UInt64: QueuedPlayoutFrame] = [:]
    private var lastPulledMarkerIDOnRoute: UInt64 = 0
    private var lastPulledTimeOnRouteMs: UInt64 = 0
    private var lastAudibleMarkerIDOnRoute: UInt64 = 0
    private var lastAudibleTimeOnRouteMs: UInt64 = 0

    private func resetPlayoutQueue(newLinkID: UUID?) {
        playoutGeneration &+= 1
        playoutLinkID = newLinkID
        playoutStreamBaseCreatedAtMs = nil
        playoutStreamBasePullMs = nil
        playoutQueue.removeAll(keepingCapacity: true)
        lastPulledMarkerIDOnRoute = 0
        lastPulledTimeOnRouteMs = 0
        lastAudibleMarkerIDOnRoute = 0
        lastAudibleTimeOnRouteMs = 0
    }

    /// Marks the healing origin timestamp (`healAtMs`). Subsequent `postHealAudibleMarkerCount` queries
    /// count ONLY audible markers captured strictly after `healAtMs` (`createdAtMs > healAtMs`) that
    /// exit playout on the matching `(linkID, routeGeneration)` and active playout generation.
    func markHealPoint(at healAtMs: UInt64) {
        postHealOriginMs = healAtMs
        postHealAudibleMarkersByRoute.removeAll(keepingCapacity: true)
    }

    func postHealAudibleMarkerCount(linkID: UUID, routeGeneration: UInt64) -> UInt64 {
        postHealAudibleMarkersByRoute[RouteGenerationKey(linkID: linkID, routeGeneration: routeGeneration)] ?? 0
    }

    /// Marks all currently open links as having a dead UDP/NAT mapping (forces full rebuild via B).
    func killCurrentMediaPaths() {
        for key in linksBySenderID.keys {
            linksBySenderID[key]?.mediaPathDead = true
        }
    }

    func dropVerificationOnReceiver(linkID: UUID) {
        guard !receiver.state.asleep else { return }
        guard receiver.state.active?.id == linkID || receiver.state.staged?.id == linkID else { return }
        stepReceiver(.link(epoch: receiver.state.epoch, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)))
    }

    func restoreVerificationOnReceiver(linkID: UUID) {
        guard !receiver.state.asleep else { return }
        guard receiver.state.active?.id == linkID || receiver.state.staged?.id == linkID else { return }
        stepReceiver(.link(epoch: receiver.state.epoch, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: receiverBoundary)))
    }

    func dropVerificationOnSender(linkID: UUID) {
        guard sender.state.wanted else { return }
        guard sender.state.active?.id == linkID || sender.state.staged?.id == linkID else { return }
        stepSender(.link(epoch: sender.state.epoch, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)))
    }

    func restoreVerificationOnSender(linkID: UUID) {
        guard sender.state.wanted else { return }
        guard sender.state.active?.id == linkID || sender.state.staged?.id == linkID else { return }
        stepSender(.link(epoch: sender.state.epoch, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: senderBoundary)))
    }

    func clearAllFaults() {
        faults = AsymmetricFaults()
        config.lossRate = 0.0
        config.blackouts = []
        config.dropNextAnswers = 0
        config.dropNextLegPackets = [:]
        config.dropCtlTransmissions = [:]
        if case let .concurrentWithICE(_, outcome, closeAfter, _, _) = config.senderApplySchedule,
           outcome != .success || closeAfter != nil
        {
            config.senderApplySchedule = .completeBeforeICE
        }
    }

    func receiverLinkID(forSenderLinkID senderID: UUID) -> UUID? {
        linksBySenderID[senderID]?.receiverLinkID
    }

    // Per-simulator freshly-allocated copies of heap-backed fixtures (`DeviceID` `[UInt8]` and `Data`)
    // so parallel `TwoMachineSimulator` workers never contend on shared ARC refcount cache lines.
    private let simPeerID: DeviceID = DeviceID(bytes: Array(UInt8(0x10)..<UInt8(0x20)))!
    private let simOfferSDP: Data = Data(Array("v=0\r\no=- 1 1 IN IP4 100.64.0.1\r\ns=-\r\n".utf8))
    private let simAnswerSDP: Data = Data(Array("v=0\r\no=- 2 1 IN IP4 100.64.0.2\r\ns=-\r\n".utf8))
    private let senderBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.2", index: 7)
    private let receiverBoundary = LinkBoundary(local: "100.64.0.2", remote: "100.64.0.1", index: 9)

    init(seed: UInt64, config: NetworkConfig, sender: S, receiver: R) {
        self.sender = sender
        self.receiver = receiver
        self.rng = SeededRNG(seed: seed)
        self.config = config
        self.outputPullPhaseMs = self.rng.nextInt(in: 0...(max(UInt64(1), config.playout.outputPullIntervalMs) - 1))
        self.queue = MinHeap { lhs, rhs in
            if lhs.timeMs != rhs.timeMs { return lhs.timeMs < rhs.timeMs }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.tieBreaker < rhs.tieBreaker
        }
    }

    // MARK: - Scheduling

    private func alarmKey(side: Side, epoch: UInt64, alarm: Alarm) -> String {
        "\(side)-\(epoch)-\(alarm.token)"
    }

    func scheduleCustom(at timeMs: UInt64, _ action: @escaping () -> Void) {
        enqueue(at: timeMs, priority: 1, kind: .custom { [weak self] in
            action()
            self?.checkInvariants()
        })
    }

    private func enqueue(at timeMs: UInt64, priority: Int, kind: SimEventKind, explicitTie: UInt64? = nil) {
        let tie = explicitTie ?? nextTieBreaker
        if explicitTie == nil { nextTieBreaker &+= 1 }
        queue.push(ScheduledItem(timeMs: timeMs, priority: priority, tieBreaker: tie, kind: kind))
    }

    private func isTunnelBlocked(_ t: UInt64) -> Bool {
        config.blackouts.contains { t >= $0.startMs && t < $0.tunnelReturnMs }
    }

    private func networkTransitMs() -> UInt64 {
        let jitter = config.jitterMs > 0 ? rng.nextInt(in: 0...config.jitterMs) : 0
        return config.oneWayDelayMs + jitter
    }

    private func packetSurvives(at sendMs: UInt64, arrivalMs: UInt64) -> Bool {
        if isTunnelBlocked(sendMs) || isTunnelBlocked(arrivalMs) {
            return false
        }
        if config.lossRate > 0 && rng.nextDouble() < config.lossRate {
            return false
        }
        return true
    }

    private func isSenderToReceiverLeg(_ leg: HandshakeLeg) -> Bool {
        switch leg {
        case .tcpSyn, .hello, .offer, .iceRequest, .dtlsFlight1, .dtlsFlight3, .pairVerifyRequest:
            return true
        case .tcpSynAck, .challenge, .answer, .iceResponse, .dtlsFlight2, .dtlsFlight4, .pairVerifyResponse:
            return false
        }
    }

    private func legPacketSurvives(_ leg: HandshakeLeg, sendMs: UInt64, arrivalMs: UInt64) -> Bool {
        if isSenderToReceiverLeg(leg) {
            if faults.dropSenderToReceiverAll { return false }
        } else {
            if faults.dropReceiverToSenderAll { return false }
        }
        if let remaining = config.dropNextLegPackets[leg], remaining > 0 {
            config.dropNextLegPackets[leg] = remaining - 1
            return false
        }
        return packetSurvives(at: sendMs, arrivalMs: arrivalMs)
    }

    private func tcpSynRtoMs(retries: Int) -> UInt64 {
        // RFC 6298 §2.1: initial SYN RTO = 1000 ms with exponential backoff.
        let shift = min(retries, 6)
        return min(UInt64(60_000), UInt64(1_000) << shift)
    }

    private func tcpDataRtoMs(pair: LinkPair, retries: Int) -> UInt64 {
        // RFC 6298 data RTO from SYN/Hello RTT sample (Darwin min RTO = 200 ms).
        let base: UInt64
        if pair.tcpSrttMs > 0 {
            base = max(UInt64(200), pair.tcpSrttMs + max(UInt64(20), pair.tcpRttvarMs * 4))
        } else {
            base = 1_000
        }
        let shift = min(retries, 6)
        return min(UInt64(60_000), base << shift)
    }

    private func stunRtoMs(retries: Int) -> UInt64 {
        // RFC 5389 §7.2.1: initial STUN RTO = 500 ms with exponential backoff.
        let shift = min(retries, 4)
        return min(UInt64(8_000), UInt64(500) << shift)
    }

    private func dtlsFlightRtoMs(retries: Int) -> UInt64 {
        // RFC 6347 §4.2.4.1: initial DTLS flight timer = 1000 ms with exponential backoff.
        let shift = min(retries, 6)
        return min(UInt64(60_000), UInt64(1_000) << shift)
    }

    private func pairVerifyRtoMs(retries: Int) -> UInt64 {
        // Post-DTLS selected-pair / SCTP init verification RTO: initial 500 ms with exponential backoff.
        let shift = min(retries, 5)
        return min(UInt64(16_000), UInt64(500) << shift)
    }

    // MARK: - Bootstrap & Main Loop

    func bootBoth(revision: UUID = TestFixtures.revision1, muted: Bool = false) {
        stepReceiver(.credential(active: revision))
        stepReceiver(.boot(Timing.defaultPort))

        if muted {
            stepSender(.mute(true))
        }
        stepSender(.foreground(true))
        stepSender(.credential(active: revision))
        stepSender(.start(simPeerID, revision: revision))
    }

    func run(until endMs: UInt64) {
        while let next = queue.pop() {
            if next.timeMs > endMs {
                // Re-insert so callers can continue advancing later.
                queue.push(next)
                nowMs = endMs
                return
            }
            nowMs = max(nowMs, next.timeMs)
            process(next.kind)
        }
        nowMs = max(nowMs, endMs)
    }

    func stepSender(_ event: Event) {
        let wasWantedBefore = sender.state.wanted
        let beforeEpoch = sender.state.epoch
        let beforeRevision = sender.state.revision
        let beforeStaged = sender.state.staged
        let wasSeekingBefore = sender.isSeeking
        let prevSelectedHealthMs = senderInvariantChecker.active?.lastSelectedHealthMs

        // Capture applying-time authenticated control receipts before `.applied(...)` runs,
        // then count effective revocations strictly upon successful commitment (and discard on failure/mismatch).
        var applyingEval: (
            linkID: UUID,
            slot: Slot,
            result: Result<Void, SignalFailure>,
            buffered: [(control: Control, receivedAtMs: UInt64, epoch: UInt64, revision: UUID)]
        )? = nil
        if case let .link(ep, id, .applied(result)) = event,
           wasWantedBefore,
           ep == beforeEpoch,
           let s = beforeStaged,
           s.id == id,
           s.phase == .applying
        {
            let buffered = linksBySenderID[id]?.applyingBufferedControls ?? []
            linksBySenderID[id]?.applyingBufferedControls.removeAll()
            applyingEval = (id, s, result, buffered)
        }

        let effects = sender.step(event, nowMs: nowMs, newID: uuids.next)

        if let eval = applyingEval,
           case .success = eval.result,
           !eval.slot.hasBoundaryMismatch,
           let committedSlot = (sender.state.staged?.id == eval.linkID ? sender.state.staged : (sender.state.active?.id == eval.linkID ? sender.state.active : nil))
        {
            var firstStateAck: UInt64? = nil
            for eff in effects {
                if case let .link(_, effLinkID, .send(.state(_, ack, _, _, _))) = eff, effLinkID == eval.linkID {
                    firstStateAck = ack
                    break
                }
            }
            lastCommittedApplyingSnapshot = CommittedApplyingSnapshot(
                timeMs: nowMs,
                linkID: eval.linkID,
                seen: committedSlot.seen,
                ack: committedSlot.ack,
                rx: committedSlot.rx,
                chosen: committedSlot.chosen,
                output: committedSlot.output,
                lastReport: committedSlot.lastReport,
                firstSentStateAck: firstStateAck
            )
        }

        if let eval = applyingEval, !eval.buffered.isEmpty {
            let hasBufferedRevoked = eval.buffered.contains { entry in
                if case let .bye(seq, reason) = entry.control,
                   reason == "revoked",
                   seq > 0,
                   entry.epoch == beforeEpoch,
                   entry.revision == beforeRevision
                {
                    return true
                }
                return false
            }
            if case .success = eval.result, !eval.slot.hasBoundaryMismatch {
                // Independently replay buffered applying-time receipts against actual sentSeq (0) on commit.
                var simSeen = eval.slot.seen
                let simSent: UInt64 = 0
                var simRx = eval.slot.rx
                var reachedEffectiveRevokeAt: UInt64? = nil
                for entry in eval.buffered where entry.epoch == beforeEpoch {
                    switch entry.control {
                    case let .health(seq, ack, rx, _, _):
                        if seq == 0 || ack > simSent || rx < simRx {
                            break
                        }
                        if seq <= simSeen { continue }
                        simSeen = seq
                        simRx = rx
                        continue
                    case let .bye(seq, reason):
                        if seq == 0 { break }
                        if seq <= simSeen { continue }
                        simSeen = seq
                        if reason == "revoked" && eval.slot.revision == beforeRevision {
                            reachedEffectiveRevokeAt = entry.receivedAtMs
                        }
                        break
                    case let .muteRequest(seq, reqID, _, _):
                        if seq == 0 || reqID == 0 { break }
                        if seq <= simSeen { continue }
                        simSeen = seq
                        continue
                    case let .pong(seq, _):
                        if seq == 0 { break }
                        if seq <= simSeen { continue }
                        simSeen = seq
                        continue
                    case .state, .ping:
                        break
                    }
                    break
                }
                if let revokeMs = reachedEffectiveRevokeAt {
                    deliveredAuthenticatedRevokedByeCount += 1
                    effectiveApplyingRevokedByeCount += 1
                    if firstAuthenticatedRevokedByeDeliveredAtMs == nil {
                        firstAuthenticatedRevokedByeDeliveredAtMs = revokeMs
                    }
                } else if hasBufferedRevoked {
                    discardedApplyingRevokedByeCount += 1
                }
            } else if hasBufferedRevoked {
                discardedApplyingRevokedByeCount += 1
            }
        }

        if wasWantedBefore && !sender.state.wanted {
            senderHaltedAtMs = nowMs
        }
        if enableMachineInvariantChecks {
            if let violation = senderInvariantChecker.check(
                event: event,
                nowMs: nowMs,
                after: sender,
                effects: effects
            ) {
                invariantViolationCount += 1
                if firstInvariantViolation == nil {
                    firstInvariantViolation = "t=\(nowMs)ms [Sender] \(violation)"
                }
            }
        }
        // Account explicitly for legitimate in-flight `health(selected: true)` reports sent earlier
        // while Mac was still selected and delivered to Sender after Mac became unselected.
        if senderHealthyWhileMacUnselectedAnchorMs != nil,
           let curSelectedHealthMs = senderInvariantChecker.active?.lastSelectedHealthMs,
           curSelectedHealthMs == nowMs,
           curSelectedHealthMs != prevSelectedHealthMs
        {
            senderHealthyWhileMacUnselectedAnchorMs = nowMs
            inFlightSelectedHealthDeliveriesWhileMacUnselected += 1
        }
        if case let .fired(_, alarm) = event,
           (alarm.kind == .report || alarm.kind == .audio),
           let linkID = alarm.link
        {
            let initiatedRecovery = !wasSeekingBefore && sender.isSeeking
            senderWatchdogExpiries.append(
                SenderWatchdogExpiryRecord(
                    timeMs: nowMs,
                    linkID: linkID,
                    kind: alarm.kind,
                    initiatedRecovery: initiatedRecovery
                )
            )
        }
        handleSenderEffects(effects)
        checkInvariants()
    }

    func stepReceiver(_ event: Event) {
        let effects = receiver.step(event, nowMs: nowMs, newID: uuids.next)
        if enableMachineInvariantChecks {
            if let violation = receiverInvariantChecker.check(
                event: event,
                nowMs: nowMs,
                after: receiver,
                effects: effects
            ) {
                invariantViolationCount += 1
                if firstInvariantViolation == nil {
                    firstInvariantViolation = "t=\(nowMs)ms [Receiver] \(violation)"
                }
            }
        }
        handleReceiverEffects(effects)
        checkInvariants()
    }

    // MARK: - Event Dispatch

    private func process(_ kind: SimEventKind) {
        switch kind {
        case let .timer(side, epoch, alarm):
            let key = alarmKey(side: side, epoch: epoch, alarm: alarm)
            if cancelledAlarms.remove(key) != nil { return }
            switch side {
            case .sender:
                stepSender(.fired(epoch: epoch, alarm))
            case .receiver:
                stepReceiver(.fired(epoch: epoch, alarm))
            }

        case let .senderEvent(ev):
            stepSender(ev)

        case let .receiverEvent(ev):
            stepReceiver(ev)

        case let .rtpTick(senderLinkID):
            handleRTPTick(senderLinkID: senderLinkID)

        case let .custom(action):
            action()
        }
    }

    // MARK: - Sender Effect Handling

    private func handleSenderEffects(_ effects: [Effect]) {
        for effect in effects {
            switch effect {
            case let .requestPermission(epoch):
                let permDelay = rng.nextInt(in: 1...5)
                enqueue(at: nowMs + permDelay, priority: 1, kind: .senderEvent(.permission(epoch, granted: true)))

            case let .checkPermissionStatus(epoch):
                let permDelay = rng.nextInt(in: 1...5)
                enqueue(at: nowMs + permDelay, priority: 1, kind: .senderEvent(.permission(epoch, granted: true)))

            case let .start(epoch, _, _):
                let startupDelay = rng.nextInt(in: 10...30)
                enqueue(at: nowMs + startupDelay, priority: 1, kind: .senderEvent(.capture(epoch, .running)))

            case .stop, .mute, .applySettings, .notify:
                break

            case let .retryCapture(epoch):
                let delay = rng.nextInt(in: 15...40)
                enqueue(at: nowMs + delay, priority: 1, kind: .senderEvent(.capture(epoch, .running)))

            case let .arm(epoch, alarm):
                // Timer tieBreaker uses alarm.token so equal-dueMs alarms fire ordered by token.
                enqueue(at: alarm.dueMs, priority: 0, kind: .timer(side: .sender, epoch: epoch, alarm: alarm), explicitTie: alarm.token)

            case let .cancel(epoch, alarm):
                cancelledAlarms.insert(alarmKey(side: .sender, epoch: epoch, alarm: alarm))

            case let .link(epoch, id, linkEffect):
                handleSenderLinkEffect(epoch: epoch, id: id, linkEffect: linkEffect)

            default:
                break
            }
        }
    }

    private func handleSenderLinkEffect(epoch: UInt64, id: UUID, linkEffect: LinkEffect) {
        switch linkEffect {
        case let .open(device, revision):
            if initialConnectedAtMs != nil {
                totalReconnectAttemptsAfterInitialConnect += 1
            }
            let initialCtlRto = config.ctl.fixedBaseRtoMs ?? config.ctl.rtoInitialMs
            var pair = LinkPair(
                senderLinkID: id,
                senderEpoch: epoch,
                receiverLinkID: nil,
                receiverEpoch: receiver.state.epoch,
                session: nil,
                ticket: nil,
                revision: revision,
                initialCtlRtoMs: initialCtlRto
            )
            pair.openStartedAtMs = nowMs
            linksBySenderID[id] = pair
            // start connect #0 immediately (+1 ms dispatch); subsequent connects
            // start every 400 ms (when maxParallelConnects > 1) as long as none has connected and
            // we are not in the last 400 ms of the 3000 ms open step.
            enqueue(at: nowMs + 1, priority: 1, kind: .custom { [weak self] in
                self?.startTCPConnect(
                    senderLinkID: id,
                    connectIndex: 0,
                    epoch: epoch,
                    device: device,
                    revision: revision
                )
            })

        case .create:
            let delay = rng.nextInt(in: 5...15)
            enqueue(at: nowMs + delay, priority: 1, kind: .senderEvent(.link(epoch: epoch, id: id, .created(.success(())))))

        case .prepare:
            let gatherDelay = rng.nextInt(in: 25...60)
            enqueue(at: nowMs + gatherDelay, priority: 1, kind: .senderEvent(.link(epoch: epoch, id: id, .prepared(.success(simOfferSDP)))))

        case let .negotiate(session, offer):
            linksBySenderID[id]?.session = session
            enqueue(at: nowMs + 1, priority: 1, kind: .custom { [weak self] in
                self?.sendOffer(senderLinkID: id, epoch: epoch, session: session, sdp: offer, retries: 0)
            })

        case .applyAnswer:
            switch config.senderApplySchedule {
            case .completeBeforeICE:
                let applyDelay = rng.nextInt(in: 5...15)
                enqueue(at: nowMs + applyDelay, priority: 1, kind: .senderEvent(.link(epoch: epoch, id: id, .applied(.success(())))))
                if let pair = linksBySenderID[id], let rID = pair.receiverLinkID {
                    enqueue(at: nowMs + applyDelay + 1, priority: 1, kind: .custom { [weak self] in
                        self?.sendICECheck(senderLinkID: id, receiverLinkID: rID, retries: 0)
                    })
                }

            case let .concurrentWithICE(applyDelayMs, outcome, closeAfterChannelOpenMs, closeFailure, oneShot):
                if oneShot {
                    config.senderApplySchedule = .completeBeforeICE
                }
                linksBySenderID[id]?.applyingCloseAfterChannelOpen = closeAfterChannelOpenMs.map { ($0, closeFailure) }
                let appliedResult: Result<Void, SignalFailure>
                switch outcome {
                case .success:
                    appliedResult = .success(())
                case let .failure(failure):
                    appliedResult = .failure(failure)
                }
                enqueue(at: nowMs + applyDelayMs, priority: 1, kind: .senderEvent(.link(epoch: epoch, id: id, .applied(appliedResult))))
                if let pair = linksBySenderID[id], let rID = pair.receiverLinkID {
                    enqueue(at: nowMs + 1, priority: 1, kind: .custom { [weak self] in
                        self?.sendICECheck(senderLinkID: id, receiverLinkID: rID, retries: 0)
                    })
                }
            }

        case let .gate(open):
            if open {
                // INVARIANT: Sender must NEVER open microphone gate before full boundary verification!
                let slot = (sender.state.active?.id == id) ? sender.state.active : (sender.state.staged?.id == id ? sender.state.staged : nil)
                if slot?.isVerified != true {
                    audioBeforeVerificationViolations += 1
                }
            }
            let wasOpen = linksBySenderID[id]?.senderGatedOpen ?? false
            linksBySenderID[id]?.senderGatedOpen = open
            if open && !wasOpen {
                enqueue(at: nowMs + 20, priority: 1, kind: .rtpTick(senderLinkID: id))
            }

        case let .send(control):
            sendCtlMessage(senderToReceiver: true, senderLinkID: id, control: control)

        case .close:
            if var pair = linksBySenderID[id] {
                if !pair.applyingBufferedControls.isEmpty {
                    let hadRevoked = pair.applyingBufferedControls.contains { entry in
                        if case let .bye(seq, reason) = entry.control, reason == "revoked", seq > 0 {
                            return true
                        }
                        return false
                    }
                    if hadRevoked {
                        discardedApplyingRevokedByeCount += 1
                    }
                    pair.applyingBufferedControls.removeAll()
                }
                pair.pendingBeforeSenderCtlOpen.removeAll()
                pair.applyingCloseAfterChannelOpen = nil
                pair.senderOpen = false
                pair.senderGatedOpen = false
                let openIndices = pair.tcpConnects.keys.filter { pair.tcpConnects[$0]?.open == true }
                for idx in openIndices {
                    pair.tcpConnects[idx]?.open = false
                    let key = pendingTcpKey(senderLinkID: id, connectIndex: idx)
                    enqueue(at: nowMs + networkTransitMs(), priority: 1, kind: .custom { [weak self] in
                        self?.receiverPendingTcpConnects.remove(key)
                    })
                }
                linksBySenderID[id] = pair
            }

        case .recheckBoundary, .answer:
            break
        }
    }

    // MARK: - Receiver Effect Handling

    private func handleReceiverEffects(_ effects: [Effect]) {
        for effect in effects {
            switch effect {
            case let .listen(token, port):
                if let port {
                    let delay = rng.nextInt(in: 5...20)
                    enqueue(
                        at: nowMs + delay,
                        priority: 1,
                        kind: .receiverEvent(
                            .listener(
                                token: token,
                                .listening(address: receiverBoundary.localAddress, index: receiverBoundary.localInterfaceIndex, port: port),
                                invalidLinks: []
                            )
                        )
                    )
                } else {
                    receiverPendingTcpConnects.removeAll()
                }

            case let .output(token, run):
                if run {
                    let delay = rng.nextInt(in: 10...30)
                    enqueue(at: nowMs + delay, priority: 1, kind: .receiverEvent(.output(token: token, .running)))
                } else {
                    // Stopping output flushes the playout device buffer immediately.
                    outputGeneration &+= 1
                    resetPlayoutQueue(newLinkID: playoutLinkID)
                }

            case let .route(from, to):
                if let from {
                    if !activeRoutes.contains(from) {
                        routeInvariantViolations += 1
                    }
                    activeRoutes.remove(from)
                } else if !activeRoutes.isEmpty {
                    routeInvariantViolations += 1
                }
                if let to {
                    if !activeRoutes.isEmpty {
                        routeInvariantViolations += 1
                    }
                    // INVARIANT: Receiver must NEVER route an unverified or wrong-revision link!
                    if let active = receiver.state.active, active.id == to {
                        if !active.isVerified || active.phase != .receiving || active.revision != receiver.state.revision {
                            audioBeforeVerificationViolations += 1
                        }
                    } else {
                        audioBeforeVerificationViolations += 1
                    }
                    activeRoutes.insert(to)
                }
                maxSimultaneousRoutes = max(maxSimultaneousRoutes, activeRoutes.count)
                // Every route transition advances routeGeneration and resets the receiver playout stage
                // (models notifyAudioOutputInterrupted).
                currentRouteGeneration &+= 1
                resetPlayoutQueue(newLinkID: to)
                if to != nil {
                    if let detachedAt = routeDetachedAtMs, nowMs >= detachedAt {
                        routeDetachDurationsMs.append(nowMs - detachedAt)
                        routeDetachedAtMs = nil
                    }
                    hasEverRouted = true
                    audibleSilenceTracker.beginWindowIfNeeded(at: nowMs)
                    routedSilenceTracker.beginWindowIfNeeded(at: nowMs)
                } else if hasEverRouted && routeDetachedAtMs == nil {
                    routeDetachedAtMs = nowMs
                }

            case let .arm(epoch, alarm):
                enqueue(at: alarm.dueMs, priority: 0, kind: .timer(side: .receiver, epoch: epoch, alarm: alarm), explicitTie: alarm.token)

            case let .cancel(epoch, alarm):
                cancelledAlarms.insert(alarmKey(side: .receiver, epoch: epoch, alarm: alarm))

            case let .reply(rID, ticket, reply):
                handleReceiverReply(receiverLinkID: rID, ticket: ticket, reply: reply)

            case let .link(epoch, rID, linkEffect):
                handleReceiverLinkEffect(epoch: epoch, rID: rID, linkEffect: linkEffect)

            case .cancelPairing, .notify:
                break

            default:
                break
            }
        }
    }

    private func handleReceiverLinkEffect(epoch: UInt64, rID: UUID, linkEffect: LinkEffect) {
        switch linkEffect {
        case .create:
            let delay = rng.nextInt(in: 5...15)
            enqueue(at: nowMs + delay, priority: 1, kind: .receiverEvent(.link(epoch: epoch, id: rID, .created(.success(())))))

        case let .answer(ticket, _, _):
            let gatherDelay = rng.nextInt(in: 25...60)
            // Snapshot current receiver revision at commit time (models store executor check).
            enqueue(at: nowMs + gatherDelay, priority: 1, kind: .custom { [weak self] in
                guard let self else { return }
                let rev = self.receiver.state.revision
                self.stepReceiver(.link(epoch: epoch, id: rID, .answerReady(ticket: ticket, revision: rev, .success(self.simAnswerSDP))))
            })

        case let .send(control):
            guard let sID = senderIDByReceiverID[rID] else { return }
            sendCtlMessage(senderToReceiver: false, senderLinkID: sID, control: control)

        case .close:
            if let sID = senderIDByReceiverID[rID], var pair = linksBySenderID[sID] {
                pair.receiverOpen = false
                linksBySenderID[sID] = pair
            }

        default:
            break
        }
    }

    // MARK: - Separate Network Handshake Legs (TCP, Hello/Challenge, Offer/Answer, ICE, DTLS, Pair Verification)

    // Leg 1: Sliding-window staggered parallel TCP 3-way handshakes:
    // - Start a new TCP connect every 400 ms while none has connected.
    // - At most 3 open at a time: when a 4th would start, close the oldest unfinished one first.
    // - No connect starts in the last 400 ms of the 3000 ms open step.
    // - First that connects is used for Hello/Challenge; all others close at once.
    // - A refusal is reported only when at least three connects were started and every started connect
    //   was refused; a connect that is still open is waited for.
    private func startTCPConnect(
        senderLinkID: UUID,
        connectIndex: Int,
        epoch: UInt64,
        device: DeviceID,
        revision: UUID
    ) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              !pair.tcpConnected,
              !pair.openReportedFailure,
              epoch == sender.state.epoch,
              sender.state.staged?.id == senderLinkID,
              sender.state.staged?.phase == .opening
        else { return }

        let openDeadlineMs = pair.openStartedAtMs + Timing.senderOpenTimeoutMs
        let staggerMs = config.connectStaggerMs
        // No connect starts in the last 400 ms of the 3000 ms open step.
        guard nowMs < openDeadlineMs, (openDeadlineMs - nowMs) > staggerMs else { return }

        let maxConcurrent = max(1, config.maxParallelConnects)
        // When a fourth (maxConcurrent+1) would start, close the oldest unfinished one FIRST!
        let openIndices = pair.tcpConnects.keys
            .filter { pair.tcpConnects[$0]?.open == true }
            .sorted()
        if openIndices.count >= maxConcurrent {
            let excess = openIndices.count - maxConcurrent + 1
            for oldestIdx in openIndices.prefix(excess) {
                pair.tcpConnects[oldestIdx]?.open = false
                pair.tcpConnects[oldestIdx]?.evicted = true
                pair.tcpConnectsEvicted += 1
                totalTcpConnectsEvicted += 1
                let evictedKey = pendingTcpKey(senderLinkID: senderLinkID, connectIndex: oldestIdx)
                enqueue(at: nowMs + networkTransitMs(), priority: 1, kind: .custom { [weak self] in
                    self?.receiverPendingTcpConnects.remove(evictedKey)
                })
            }
        }

        pair.tcpConnects[connectIndex] = LinkPair.TcpConnectAttempt(index: connectIndex)
        pair.tcpConnectsStarted += 1
        pair.tcpConnectStartOffsetsMs.append(nowMs >= pair.openStartedAtMs ? (nowMs - pair.openStartedAtMs) : 0)
        if pair.firstSynSentAtMs == nil {
            pair.firstSynSentAtMs = nowMs
        }
        let concurrentOpen = pair.tcpConnects.values.filter(\.open).count
        maxObservedConcurrentClientConnects = max(maxObservedConcurrentClientConnects, concurrentOpen)
        linksBySenderID[senderLinkID] = pair
        totalTcpConnectsStarted += 1

        // Schedule next staggered connect 400 ms later if outside the last 400 ms of the 3000 ms open step
        // (and not in single-connect isolation mode).
        if maxConcurrent > 1 && staggerMs > 0 {
            let nextStartMs = nowMs + staggerMs
            if nextStartMs < openDeadlineMs && (openDeadlineMs - nextStartMs) > staggerMs {
                enqueue(at: nextStartMs, priority: 1, kind: .custom { [weak self] in
                    self?.startTCPConnect(
                        senderLinkID: senderLinkID,
                        connectIndex: connectIndex + 1,
                        epoch: epoch,
                        device: device,
                        revision: revision
                    )
                })
            }
        }

        sendTCPSyn(
            senderLinkID: senderLinkID,
            connectIndex: connectIndex,
            epoch: epoch,
            device: device,
            revision: revision,
            retries: 0
        )
    }

    private func sendTCPSyn(
        senderLinkID: UUID,
        connectIndex: Int,
        epoch: UInt64,
        device: DeviceID,
        revision: UUID,
        retries: Int
    ) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              !pair.tcpConnected,
              !pair.openReportedFailure,
              var attempt = pair.tcpConnects[connectIndex],
              attempt.open,
              epoch == sender.state.epoch,
              sender.state.staged?.id == senderLinkID,
              sender.state.staged?.phase == .opening
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.tcpSyn, default: 0] += 1
        }
        attempt.synRetries = retries
        if retries == 0 {
            attempt.synSentAtMs = nowMs
        }
        pair.tcpConnects[connectIndex] = attempt
        linksBySenderID[senderLinkID] = pair

        let rto = tcpSynRtoMs(retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  !cur.tcpConnected,
                  !cur.openReportedFailure,
                  let curAttempt = cur.tcpConnects[connectIndex],
                  curAttempt.open,
                  curAttempt.synRetries == retries
            else { return }
            self.sendTCPSyn(
                senderLinkID: senderLinkID,
                connectIndex: connectIndex,
                epoch: epoch,
                device: device,
                revision: revision,
                retries: retries + 1
            )
        })

        let thisSynSendMs = nowMs
        let arrivalAtMac = nowMs + networkTransitMs()
        guard legPacketSurvives(.tcpSyn, sendMs: nowMs, arrivalMs: arrivalAtMac) else { return }

        enqueue(at: arrivalAtMac, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  !cur.tcpConnected,
                  !cur.openReportedFailure,
                  cur.tcpConnects[connectIndex]?.open == true
            else { return }

            // Check for TCP connection refusal (ECONNREFUSED / RST).
            var isRefused = false
            if self.config.refuseAllTcpConnects {
                isRefused = true
            } else if self.config.refuseNextTcpConnects > 0 {
                self.config.refuseNextTcpConnects -= 1
                isRefused = true
            }
            if isRefused {
                let rstArrivalAtIPad = self.nowMs + self.networkTransitMs()
                guard self.legPacketSurvives(.tcpSynAck, sendMs: self.nowMs, arrivalMs: rstArrivalAtIPad) else { return }
                self.enqueue(at: rstArrivalAtIPad, priority: 1, kind: .custom { [weak self] in
                    self?.handleTCPConnectRefused(senderLinkID: senderLinkID, connectIndex: connectIndex, epoch: epoch)
                })
                return
            }

            guard !self.receiver.state.asleep,
                  case .listening = self.receiver.state.listener
            else { return }

            let pendingKey = self.pendingTcpKey(senderLinkID: senderLinkID, connectIndex: connectIndex)
            if !self.receiverPendingTcpConnects.contains(pendingKey) {
                guard self.receiverPendingTcpConnects.count < Timing.maxPendingConnectionsPerSource else {
                    return
                }
                self.receiverPendingTcpConnects.insert(pendingKey)
                self.maxObservedPendingConnections = max(self.maxObservedPendingConnections, self.receiverPendingTcpConnects.count)
                // Listener frame-wait timeout releases idle pending connections after 5 s.
                self.enqueue(at: self.nowMs + Timing.frameWaitTimeoutMs, priority: 1, kind: .custom { [weak self] in
                    self?.receiverPendingTcpConnects.remove(pendingKey)
                })
            }

            self.handshakeLegCompletions.append((.tcpSyn, self.nowMs, senderLinkID))
            let arrivalAtIPad = self.nowMs + self.networkTransitMs()
            guard self.legPacketSurvives(.tcpSynAck, sendMs: self.nowMs, arrivalMs: arrivalAtIPad) else { return }

            self.enqueue(at: arrivalAtIPad, priority: 1, kind: .custom { [weak self] in
                guard let self,
                      var p = self.linksBySenderID[senderLinkID],
                      p.senderOpen,
                      !p.tcpConnected,
                      !p.openReportedFailure,
                      let winningAttempt = p.tcpConnects[connectIndex],
                      winningAttempt.open,
                      epoch == self.sender.state.epoch,
                      self.sender.state.staged?.id == senderLinkID,
                      self.sender.state.staged?.phase == .opening
                else { return }

                p.tcpConnected = true
                p.winningTcpConnectIndex = connectIndex
                p.winningSynSentAtMs = winningAttempt.synSentAtMs
                p.winningSynActualSendMs = thisSynSendMs
                p.tcpConnectedAtMs = self.nowMs
                // Close all other started sub-connects immediately!
                for otherIdx in p.tcpConnects.keys where otherIdx != connectIndex {
                    if p.tcpConnects[otherIdx]?.open == true {
                        p.tcpConnects[otherIdx]?.open = false
                        p.tcpConnectsClosedOnWin += 1
                        self.totalTcpConnectsClosedOnWin += 1
                        let loserKey = self.pendingTcpKey(senderLinkID: senderLinkID, connectIndex: otherIdx)
                        self.enqueue(at: self.nowMs + self.networkTransitMs(), priority: 1, kind: .custom { [weak self] in
                            self?.receiverPendingTcpConnects.remove(loserKey)
                        })
                    }
                }
                if retries == 0 && self.nowMs >= winningAttempt.synSentAtMs {
                    let rtt = max(UInt64(1), self.nowMs - winningAttempt.synSentAtMs)
                    p.tcpSrttMs = rtt
                    p.tcpRttvarMs = max(UInt64(1), rtt / 2)
                }
                self.linksBySenderID[senderLinkID] = p
                self.handshakeLegCompletions.append((.tcpSynAck, self.nowMs, senderLinkID))
                // Piggyback ACK + Hello immediately upon SYN-ACK receipt.
                self.sendHello(senderLinkID: senderLinkID, epoch: epoch, device: device, revision: revision, retries: 0)
            })
        })
    }

    private func handleTCPConnectRefused(senderLinkID: UUID, connectIndex: Int, epoch: UInt64) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              !pair.tcpConnected,
              !pair.openReportedFailure,
              var attempt = pair.tcpConnects[connectIndex],
              attempt.open,
              epoch == sender.state.epoch,
              sender.state.staged?.id == senderLinkID,
              sender.state.staged?.phase == .opening
        else { return }

        attempt.open = false
        attempt.refused = true
        pair.tcpConnects[connectIndex] = attempt
        pair.tcpConnectsRefused += 1
        totalTcpConnectsRefused += 1

        // "A refusal is reported only when at least three connects were started
        // and every started connect was refused; a connect that is still open is waited for."
        let refusalThreshold = max(Timing.senderMaxParallelConnects, config.maxParallelConnects)
        let allStartedRefused = pair.tcpConnectsStarted >= refusalThreshold
            && pair.tcpConnectsRefused == pair.tcpConnectsStarted
            && pair.tcpConnectsEvicted == 0
            && !pair.tcpConnects.values.contains(where: \.open)

        if allStartedRefused {
            pair.openReportedFailure = true
            linksBySenderID[senderLinkID] = pair
            openRefusalReports.append((nowMs, senderLinkID, pair.tcpConnectsRefused))
            stepSender(.link(epoch: epoch, id: senderLinkID, .opened(.failure(.unavailable))))
            return
        }

        linksBySenderID[senderLinkID] = pair
    }

    // Leg 2a: Hello (iPad->Mac over established TCP) with RFC 6298 data RTO.
    private func sendHello(senderLinkID: UUID, epoch: UInt64, device: DeviceID, revision: UUID, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              pair.tcpConnected,
              !pair.helloReceivedAtMac,
              epoch == sender.state.epoch,
              sender.state.staged?.id == senderLinkID,
              sender.state.staged?.phase == .opening
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.hello, default: 0] += 1
        }
        pair.helloRetries = retries
        if retries == 0 {
            pair.helloSentAtMs = nowMs
        }
        linksBySenderID[senderLinkID] = pair

        let rto = tcpDataRtoMs(pair: pair, retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  !cur.helloReceivedAtMac,
                  cur.helloRetries == retries
            else { return }
            self.sendHello(senderLinkID: senderLinkID, epoch: epoch, device: device, revision: revision, retries: retries + 1)
        })

        let arrivalAtMac = nowMs + networkTransitMs()
        guard legPacketSurvives(.hello, sendMs: nowMs, arrivalMs: arrivalAtMac) else { return }

        enqueue(at: arrivalAtMac, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  var p = self.linksBySenderID[senderLinkID],
                  p.senderOpen,
                  !p.helloReceivedAtMac
            else { return }

            p.helloReceivedAtMac = true
            self.linksBySenderID[senderLinkID] = p
            self.handshakeLegCompletions.append((.hello, self.nowMs, senderLinkID))

            let outcome: Result<LinkBoundary, SignalFailure>
            if self.receiver.state.asleep {
                outcome = .failure(.unavailable)
            } else if self.receiver.state.revision == nil {
                outcome = .failure(.notRecognised)
            } else {
                outcome = .success(self.senderBoundary)
            }
            self.sendChallenge(senderLinkID: senderLinkID, epoch: epoch, outcome: outcome, retries: 0)
        })
    }

    // Leg 2b: Challenge or RejectPlain (Mac->iPad over established TCP) with RFC 6298 data RTO.
    private func sendChallenge(senderLinkID: UUID, epoch: UInt64, outcome: Result<LinkBoundary, SignalFailure>, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              !pair.challengeReceivedAtIPad,
              epoch == sender.state.epoch,
              sender.state.staged?.id == senderLinkID,
              sender.state.staged?.phase == .opening
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.challenge, default: 0] += 1
        }
        pair.challengeRetries = retries
        linksBySenderID[senderLinkID] = pair

        let rto = tcpDataRtoMs(pair: pair, retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  !cur.challengeReceivedAtIPad,
                  cur.challengeRetries == retries
            else { return }
            self.sendChallenge(senderLinkID: senderLinkID, epoch: epoch, outcome: outcome, retries: retries + 1)
        })

        let arrivalAtIPad = nowMs + networkTransitMs()
        guard legPacketSurvives(.challenge, sendMs: nowMs, arrivalMs: arrivalAtIPad) else { return }

        enqueue(at: arrivalAtIPad, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  var p = self.linksBySenderID[senderLinkID],
                  p.senderOpen,
                  !p.challengeReceivedAtIPad,
                  epoch == self.sender.state.epoch,
                  self.sender.state.staged?.id == senderLinkID,
                  self.sender.state.staged?.phase == .opening
            else { return }

            p.challengeReceivedAtIPad = true
            p.openedAtMs = self.nowMs
            if p.helloRetries == 0 && retries == 0 && self.nowMs >= p.helloSentAtMs {
                let sample = max(UInt64(1), self.nowMs - p.helloSentAtMs)
                let diff = sample > p.tcpSrttMs ? (sample - p.tcpSrttMs) : (p.tcpSrttMs - sample)
                p.tcpRttvarMs = max(UInt64(1), (3 * p.tcpRttvarMs + diff) / 4)
                p.tcpSrttMs = max(UInt64(1), (7 * p.tcpSrttMs + sample) / 8)
            }
            self.linksBySenderID[senderLinkID] = p
            self.handshakeLegCompletions.append((.challenge, self.nowMs, senderLinkID))
            self.stepSender(.link(epoch: epoch, id: senderLinkID, .opened(outcome)))
        })
    }

    // Leg 3a: Offer (iPad->Mac over established TCP) with RFC 6298 data RTO.
    private func sendOffer(senderLinkID: UUID, epoch: UInt64, session: UUID, sdp: Data, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              !pair.offerReceivedAtMac,
              epoch == sender.state.epoch,
              sender.state.staged?.id == senderLinkID,
              sender.state.staged?.phase == .negotiating
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.offer, default: 0] += 1
        }
        pair.offerRetries = retries
        linksBySenderID[senderLinkID] = pair

        let rto = tcpDataRtoMs(pair: pair, retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  !cur.offerReceivedAtMac,
                  cur.offerRetries == retries
            else { return }
            self.sendOffer(senderLinkID: senderLinkID, epoch: epoch, session: session, sdp: sdp, retries: retries + 1)
        })

        let arrivalAtMac = nowMs + networkTransitMs()
        guard legPacketSurvives(.offer, sendMs: nowMs, arrivalMs: arrivalAtMac) else { return }

        enqueue(at: arrivalAtMac, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  var current = self.linksBySenderID[senderLinkID],
                  current.senderOpen,
                  !current.offerReceivedAtMac
            else { return }

            current.offerReceivedAtMac = true
            if let winIdx = current.winningTcpConnectIndex {
                self.receiverPendingTcpConnects.remove(self.pendingTcpKey(senderLinkID: senderLinkID, connectIndex: winIdx))
            }
            let rID = self.uuids.next()
            let ticket = self.uuids.next()
            current.receiverLinkID = rID
            current.receiverEpoch = self.receiver.state.epoch
            current.ticket = ticket
            current.receiverOpen = true
            self.linksBySenderID[senderLinkID] = current
            self.senderIDByReceiverID[rID] = senderLinkID
            self.handshakeLegCompletions.append((.offer, self.nowMs, senderLinkID))
            self.stepReceiver(
                .offer(
                    id: rID,
                    ticket: ticket,
                    peer: self.simPeerID,
                    revision: current.revision,
                    session: session,
                    boundary: self.receiverBoundary,
                    sdp: sdp
                )
            )
        })
    }

    // Leg 3b: Answer or Reject (Mac->iPad over established TCP) with RFC 6298 data RTO.
    private func handleReceiverReply(receiverLinkID: UUID, ticket: UUID, reply: Reply) {
        guard let sID = senderIDByReceiverID[receiverLinkID],
              let pair = linksBySenderID[sID]
        else { return }

        if case let .answer(answerSDP) = reply {
            if config.dropNextAnswers > 0 {
                config.dropNextAnswers -= 1
                switch config.answerDropMode {
                case .tcpWriteFailure:
                    enqueue(at: nowMs + 10, priority: 1, kind: .receiverEvent(.replied(id: receiverLinkID, ticket: ticket, .failure(.timeout))))
                case .silentWireDrop:
                    // Mac's TCP write appears to succeed, but the Answer packet vanishes on the wire.
                    enqueue(at: nowMs + 5, priority: 1, kind: .receiverEvent(.replied(id: receiverLinkID, ticket: ticket, .success(()))))
                }
                return
            }

            enqueue(at: nowMs + 2, priority: 1, kind: .receiverEvent(.replied(id: receiverLinkID, ticket: ticket, .success(()))))
            sendReplyOverTCP(senderLinkID: sID, epoch: pair.senderEpoch, result: .success(answerSDP), retries: 0)
            return
        }

        // Non-answer replies (busy, notRecognised, noCandidate, internalError, close).
        let failure: SignalFailure
        switch reply {
        case .busy: failure = .busy
        case .notRecognised: failure = .notRecognised
        case .noCandidate: failure = .noCandidate
        case .internalError: failure = .internalError
        case .close: failure = .unavailable
        case .answer: return
        }
        sendReplyOverTCP(senderLinkID: sID, epoch: pair.senderEpoch, result: .failure(failure), retries: 0)
    }

    private func sendReplyOverTCP(senderLinkID: UUID, epoch: UInt64, result: Result<Data, SignalFailure>, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              !pair.replyReceivedAtIPad,
              epoch == sender.state.epoch,
              sender.state.staged?.id == senderLinkID,
              sender.state.staged?.phase == .negotiating
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.answer, default: 0] += 1
        }
        pair.replyRetries = retries
        linksBySenderID[senderLinkID] = pair

        let rto = tcpDataRtoMs(pair: pair, retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  !cur.replyReceivedAtIPad,
                  cur.replyRetries == retries
            else { return }
            self.sendReplyOverTCP(senderLinkID: senderLinkID, epoch: epoch, result: result, retries: retries + 1)
        })

        let arrivalAtIPad = nowMs + networkTransitMs()
        guard legPacketSurvives(.answer, sendMs: nowMs, arrivalMs: arrivalAtIPad) else { return }

        enqueue(at: arrivalAtIPad, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  var p = self.linksBySenderID[senderLinkID],
                  p.senderOpen,
                  !p.replyReceivedAtIPad,
                  epoch == self.sender.state.epoch,
                  self.sender.state.staged?.id == senderLinkID,
                  self.sender.state.staged?.phase == .negotiating
            else { return }

            p.replyReceivedAtIPad = true
            self.linksBySenderID[senderLinkID] = p
            self.handshakeLegCompletions.append((.answer, self.nowMs, senderLinkID))
            self.stepSender(.link(epoch: epoch, id: senderLinkID, .negotiated(result)))
        })
    }

    // Leg 4: ICE connectivity checks (UDP STUN Binding Request iPad->Mac, Response Mac->iPad) with RFC 5389 RTO.
    private func sendICECheck(senderLinkID: UUID, receiverLinkID: UUID, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              pair.receiverOpen,
              pair.receiverLinkID == receiverLinkID,
              !pair.iceEstablished,
              !pair.mediaPathDead
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.iceRequest, default: 0] += 1
        }
        pair.iceRetries = retries
        linksBySenderID[senderLinkID] = pair

        let rto = stunRtoMs(retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  cur.receiverOpen,
                  !cur.iceEstablished,
                  cur.iceRetries == retries
            else { return }
            self.sendICECheck(senderLinkID: senderLinkID, receiverLinkID: receiverLinkID, retries: retries + 1)
        })

        let arrivalAtMac = nowMs + networkTransitMs()
        guard legPacketSurvives(.iceRequest, sendMs: nowMs, arrivalMs: arrivalAtMac) else { return }

        enqueue(at: arrivalAtMac, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  var p = self.linksBySenderID[senderLinkID],
                  p.senderOpen,
                  p.receiverOpen,
                  p.receiverLinkID == receiverLinkID,
                  !p.mediaPathDead
            else { return }

            if !p.receiverICEConnected {
                p.receiverICEConnected = true
                self.linksBySenderID[senderLinkID] = p
                self.handshakeLegCompletions.append((.iceRequest, self.nowMs, senderLinkID))
                self.stepReceiver(.link(epoch: p.receiverEpoch, id: receiverLinkID, .transport(iceConnected: true, dtlsConnected: false, selected: nil)))
            }
            guard self.linksBySenderID[senderLinkID]?.receiverOpen == true else { return }

            let arrivalAtIPad = self.nowMs + self.networkTransitMs()
            guard self.legPacketSurvives(.iceResponse, sendMs: self.nowMs, arrivalMs: arrivalAtIPad) else { return }

            self.enqueue(at: arrivalAtIPad, priority: 1, kind: .custom { [weak self] in
                guard let self,
                      var cur = self.linksBySenderID[senderLinkID],
                      cur.senderOpen,
                      cur.receiverOpen,
                      !cur.iceEstablished,
                      !cur.mediaPathDead
                else { return }

                cur.iceEstablished = true
                self.linksBySenderID[senderLinkID] = cur
                self.handshakeLegCompletions.append((.iceResponse, self.nowMs, senderLinkID))
                self.stepSender(.link(epoch: cur.senderEpoch, id: senderLinkID, .transport(iceConnected: true, dtlsConnected: false, selected: nil)))
                guard self.linksBySenderID[senderLinkID]?.senderOpen == true else { return }
                self.sendDTLSFlight1(senderLinkID: senderLinkID, receiverLinkID: receiverLinkID, retries: 0)
            })
        })
    }

    // Leg 5a: DTLS 1.2 Flight 1 (ClientHello) -> Flight 2 (ServerHello..ServerHelloDone), RFC 6347 flight RTO.
    private func sendDTLSFlight1(senderLinkID: UUID, receiverLinkID: UUID, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              pair.receiverOpen,
              pair.receiverLinkID == receiverLinkID,
              !pair.dtlsFlight2Received,
              !pair.mediaPathDead
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.dtlsFlight1, default: 0] += 1
        }
        pair.dtlsF1Retries = retries
        linksBySenderID[senderLinkID] = pair

        let rto = dtlsFlightRtoMs(retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  cur.receiverOpen,
                  !cur.dtlsFlight2Received,
                  cur.dtlsF1Retries == retries
            else { return }
            self.sendDTLSFlight1(senderLinkID: senderLinkID, receiverLinkID: receiverLinkID, retries: retries + 1)
        })

        let arrivalAtMac = nowMs + networkTransitMs()
        guard legPacketSurvives(.dtlsFlight1, sendMs: nowMs, arrivalMs: arrivalAtMac) else { return }

        enqueue(at: arrivalAtMac, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  var p = self.linksBySenderID[senderLinkID],
                  p.senderOpen,
                  p.receiverOpen,
                  !p.dtlsFlight2Received,
                  !p.mediaPathDead
            else { return }

            if !p.dtlsFlight1Recorded {
                p.dtlsFlight1Recorded = true
                self.linksBySenderID[senderLinkID] = p
                self.handshakeLegCompletions.append((.dtlsFlight1, self.nowMs, senderLinkID))
            }

            let serverProc = self.rng.nextInt(in: 2...5)
            self.enqueue(at: self.nowMs + serverProc, priority: 1, kind: .custom { [weak self] in
                guard let self,
                      let cur = self.linksBySenderID[senderLinkID],
                      cur.senderOpen,
                      cur.receiverOpen,
                      !cur.dtlsFlight2Received,
                      !cur.mediaPathDead
                else { return }

                let arrivalAtIPad = self.nowMs + self.networkTransitMs()
                guard self.legPacketSurvives(.dtlsFlight2, sendMs: self.nowMs, arrivalMs: arrivalAtIPad) else { return }

                self.enqueue(at: arrivalAtIPad, priority: 1, kind: .custom { [weak self] in
                    guard let self,
                          var done = self.linksBySenderID[senderLinkID],
                          done.senderOpen,
                          done.receiverOpen,
                          !done.dtlsFlight2Received,
                          !done.mediaPathDead
                    else { return }

                    done.dtlsFlight2Received = true
                    self.linksBySenderID[senderLinkID] = done
                    self.handshakeLegCompletions.append((.dtlsFlight2, self.nowMs, senderLinkID))

                    let clientProc = self.rng.nextInt(in: 5...10)
                    self.enqueue(at: self.nowMs + clientProc, priority: 1, kind: .custom { [weak self] in
                        self?.sendDTLSFlight3(senderLinkID: senderLinkID, receiverLinkID: receiverLinkID, retries: 0)
                    })
                })
            })
        })
    }

    // Leg 5b: DTLS 1.2 Flight 3 (ClientCert..Finished) -> Flight 4 (CCS/Finished), RFC 6347 flight RTO.
    private func sendDTLSFlight3(senderLinkID: UUID, receiverLinkID: UUID, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              pair.receiverOpen,
              pair.receiverLinkID == receiverLinkID,
              !pair.dtlsCompletedAtIPad,
              !pair.mediaPathDead
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.dtlsFlight3, default: 0] += 1
        }
        pair.dtlsF3Retries = retries
        linksBySenderID[senderLinkID] = pair

        let rto = dtlsFlightRtoMs(retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  cur.receiverOpen,
                  !cur.dtlsCompletedAtIPad,
                  cur.dtlsF3Retries == retries
            else { return }
            self.sendDTLSFlight3(senderLinkID: senderLinkID, receiverLinkID: receiverLinkID, retries: retries + 1)
        })

        let arrivalAtMac = nowMs + networkTransitMs()
        guard legPacketSurvives(.dtlsFlight3, sendMs: nowMs, arrivalMs: arrivalAtMac) else { return }

        enqueue(at: arrivalAtMac, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let p = self.linksBySenderID[senderLinkID],
                  p.senderOpen,
                  p.receiverOpen,
                  !p.mediaPathDead
            else { return }

            let serverVerify: UInt64 = p.dtlsCompletedAtMac ? 0 : self.rng.nextInt(in: 5...10)
            self.enqueue(at: self.nowMs + serverVerify, priority: 1, kind: .custom { [weak self] in
                guard let self,
                      var cur = self.linksBySenderID[senderLinkID],
                      cur.senderOpen,
                      cur.receiverOpen,
                      !cur.mediaPathDead
                else { return }

                if !cur.dtlsCompletedAtMac {
                    cur.dtlsCompletedAtMac = true
                    self.linksBySenderID[senderLinkID] = cur
                    self.handshakeLegCompletions.append((.dtlsFlight3, self.nowMs, senderLinkID))
                    self.stepReceiver(.link(epoch: cur.receiverEpoch, id: receiverLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)))
                }
                guard self.linksBySenderID[senderLinkID]?.receiverOpen == true else { return }

                let arrivalAtIPad = self.nowMs + self.networkTransitMs()
                guard self.legPacketSurvives(.dtlsFlight4, sendMs: self.nowMs, arrivalMs: arrivalAtIPad) else { return }

                self.enqueue(at: arrivalAtIPad, priority: 1, kind: .custom { [weak self] in
                    guard let self,
                          var done = self.linksBySenderID[senderLinkID],
                          done.senderOpen,
                          done.receiverOpen,
                          !done.dtlsCompletedAtIPad,
                          !done.mediaPathDead
                    else { return }

                    done.dtlsCompletedAtIPad = true
                    self.linksBySenderID[senderLinkID] = done
                    self.handshakeLegCompletions.append((.dtlsFlight4, self.nowMs, senderLinkID))

                    let clientVerify = self.rng.nextInt(in: 5...10)
                    self.enqueue(at: self.nowMs + clientVerify, priority: 1, kind: .custom { [weak self] in
                        guard let self,
                              let latest = self.linksBySenderID[senderLinkID],
                              latest.senderOpen,
                              latest.receiverOpen,
                              !latest.mediaPathDead
                        else { return }
                        if case .transportBeforeChannelOpen = self.config.senderCallbackOrder {
                            self.stepSender(.link(epoch: latest.senderEpoch, id: senderLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: nil)))
                        }
                        guard self.linksBySenderID[senderLinkID]?.senderOpen == true else { return }
                        self.sendPairVerify(senderLinkID: senderLinkID, receiverLinkID: receiverLinkID, retries: 0)
                    })
                })
            })
        })
    }

    // Leg 6: Post-DTLS selected-pair verification & SCTP ctl open (UDP Request iPad->Mac, Response Mac->iPad).
    private func sendPairVerify(senderLinkID: UUID, receiverLinkID: UUID, retries: Int) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen,
              pair.receiverOpen,
              pair.receiverLinkID == receiverLinkID,
              !pair.pairVerifiedAtIPad,
              !pair.mediaPathDead
        else { return }

        if retries > 0 {
            handshakeLegRetransmissions[.pairVerifyRequest, default: 0] += 1
        }
        pair.pairVerifyRetries = retries
        linksBySenderID[senderLinkID] = pair

        let rto = pairVerifyRtoMs(retries: retries)
        enqueue(at: nowMs + rto, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let cur = self.linksBySenderID[senderLinkID],
                  cur.senderOpen,
                  cur.receiverOpen,
                  !cur.pairVerifiedAtIPad,
                  cur.pairVerifyRetries == retries
            else { return }
            self.sendPairVerify(senderLinkID: senderLinkID, receiverLinkID: receiverLinkID, retries: retries + 1)
        })

        let arrivalAtMac = nowMs + networkTransitMs()
        guard legPacketSurvives(.pairVerifyRequest, sendMs: nowMs, arrivalMs: arrivalAtMac) else { return }

        enqueue(at: arrivalAtMac, priority: 1, kind: .custom { [weak self] in
            guard let self,
                  let p = self.linksBySenderID[senderLinkID],
                  p.senderOpen,
                  p.receiverOpen,
                  !p.mediaPathDead
            else { return }

            let macVerifyDelay: UInt64 = p.pairVerifiedAtMac ? 0 : self.rng.nextInt(in: 5...10)
            self.enqueue(at: self.nowMs + macVerifyDelay, priority: 1, kind: .custom { [weak self] in
                guard let self,
                      var cur = self.linksBySenderID[senderLinkID],
                      cur.senderOpen,
                      cur.receiverOpen,
                      !cur.mediaPathDead
                else { return }

                if !cur.pairVerifiedAtMac {
                    cur.pairVerifiedAtMac = true
                    self.linksBySenderID[senderLinkID] = cur
                    self.handshakeLegCompletions.append((.pairVerifyRequest, self.nowMs, senderLinkID))
                    self.stepReceiver(.link(epoch: cur.receiverEpoch, id: receiverLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: self.receiverBoundary)))
                    guard self.linksBySenderID[senderLinkID]?.receiverOpen == true else { return }
                    self.linksBySenderID[senderLinkID]?.receiverCtlOpen = true
                    self.stepReceiver(.link(epoch: cur.receiverEpoch, id: receiverLinkID, .channelOpen))
                }
                guard self.linksBySenderID[senderLinkID]?.receiverOpen == true else { return }

                let arrivalAtIPad = self.nowMs + self.networkTransitMs()
                guard self.legPacketSurvives(.pairVerifyResponse, sendMs: self.nowMs, arrivalMs: arrivalAtIPad) else { return }

                self.enqueue(at: arrivalAtIPad, priority: 1, kind: .custom { [weak self] in
                    guard let self,
                          var done = self.linksBySenderID[senderLinkID],
                          done.senderOpen,
                          done.receiverOpen,
                          !done.pairVerifiedAtIPad,
                          !done.mediaPathDead
                    else { return }

                    done.pairVerifiedAtIPad = true
                    self.linksBySenderID[senderLinkID] = done
                    self.handshakeLegCompletions.append((.pairVerifyResponse, self.nowMs, senderLinkID))

                    let ipadVerifyDelay = self.rng.nextInt(in: 5...10)
                    self.enqueue(at: self.nowMs + ipadVerifyDelay, priority: 1, kind: .custom { [weak self] in
                        guard let self,
                              let latest = self.linksBySenderID[senderLinkID],
                              latest.senderOpen,
                              latest.receiverOpen,
                              !latest.mediaPathDead
                        else { return }
                        switch self.config.senderCallbackOrder {
                        case .transportBeforeChannelOpen:
                            self.stepSender(.link(epoch: latest.senderEpoch, id: senderLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: self.senderBoundary)))
                            guard self.linksBySenderID[senderLinkID]?.senderOpen == true else { return }
                            self.publishSenderChannelOpenAndFlush(senderLinkID: senderLinkID, senderEpoch: latest.senderEpoch)

                        case let .channelOpenBeforeTransport(transportDelayMs):
                            self.publishSenderChannelOpenAndFlush(senderLinkID: senderLinkID, senderEpoch: latest.senderEpoch)
                            guard self.linksBySenderID[senderLinkID]?.senderOpen == true else { return }
                            let deliverTransportAt = self.nowMs + transportDelayMs
                            self.enqueue(at: deliverTransportAt, priority: 1, kind: .custom { [weak self] in
                                guard let self,
                                      let cur = self.linksBySenderID[senderLinkID],
                                      cur.senderOpen,
                                      cur.receiverOpen,
                                      !cur.mediaPathDead
                                else { return }
                                self.stepSender(.link(epoch: cur.senderEpoch, id: senderLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: self.senderBoundary)))
                            })
                        }
                    })
                })
            })
        })
    }

    // MARK: - Reliable Ordered Control Channel (RFC 4960 / WebRTC dcSCTP Model)

    private func sendCtlMessage(senderToReceiver: Bool, senderLinkID: UUID, control: Control) {
        guard var pair = linksBySenderID[senderLinkID],
              senderToReceiver ? pair.senderOpen : pair.receiverOpen
        else { return }

        // If the opposite direction has a pending delayed SACK on this link, piggyback/flush it now (RFC 4960 §6.2).
        let flushOppositeSack: Bool = senderToReceiver ? pair.r2s.delayedSackArmed : pair.s2r.delayedSackArmed

        let idx: Int
        let rtoToArm: UInt64?
        let t3Gen: UInt64

        if senderToReceiver {
            idx = pair.s2r.sent.count
            pair.s2r.sent.append(control)
            pair.s2r.unacked[idx] = SctpChunk(index: idx, control: control, firstSentAtMs: nowMs, lastSentAtMs: nowMs)
            if !pair.s2r.t3Armed {
                pair.s2r.t3Armed = true
                pair.s2r.t3Generation &+= 1
                rtoToArm = pair.s2r.currentRtoMs
            } else {
                rtoToArm = nil
            }
            t3Gen = pair.s2r.t3Generation
        } else {
            idx = pair.r2s.sent.count
            pair.r2s.sent.append(control)
            pair.r2s.unacked[idx] = SctpChunk(index: idx, control: control, firstSentAtMs: nowMs, lastSentAtMs: nowMs)
            if !pair.r2s.t3Armed {
                pair.r2s.t3Armed = true
                pair.r2s.t3Generation &+= 1
                rtoToArm = pair.r2s.currentRtoMs
            } else {
                rtoToArm = nil
            }
            t3Gen = pair.r2s.t3Generation
        }
        linksBySenderID[senderLinkID] = pair

        if flushOppositeSack {
            sendCtlSack(forDirectionSenderToReceiver: !senderToReceiver, senderLinkID: senderLinkID)
        }

        if let rto = rtoToArm {
            scheduleCtlT3Rtx(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, generation: t3Gen, afterMs: rto)
        }

        transmitCtlChunk(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, index: idx, control: control)
    }

    private func scheduleCtlT3Rtx(senderToReceiver: Bool, senderLinkID: UUID, generation: UInt64, afterMs: UInt64) {
        enqueue(at: nowMs + afterMs, priority: 1, kind: .custom { [weak self] in
            self?.handleCtlT3RtxTimeout(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, expectedGeneration: generation)
        })
    }

    private func transmitCtlChunk(senderToReceiver: Bool, senderLinkID: UUID, index: Int, control: Control) {
        guard let pair = linksBySenderID[senderLinkID],
              pair.senderOpen && pair.receiverOpen
        else { return }

        let dropKey = CtlDropKey(senderToReceiver: senderToReceiver, messageIndex: index)
        if let remaining = config.dropCtlTransmissions[dropKey], remaining > 0 {
            config.dropCtlTransmissions[dropKey] = remaining - 1
            return
        }

        if senderToReceiver {
            if faults.dropSenderToReceiverAll || faults.dropSenderToReceiverCtl { return }
        } else {
            if faults.dropReceiverToSenderAll || faults.dropReceiverToSenderCtl { return }
        }

        let transit = networkTransitMs()
        let arrival = nowMs + transit
        guard !pair.mediaPathDead && packetSurvives(at: nowMs, arrivalMs: arrival) else { return }

        enqueue(at: arrival, priority: 1, kind: .custom { [weak self] in
            self?.handleCtlChunkArrive(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, index: index, control: control)
        })
    }

    private func handleCtlT3RtxTimeout(senderToReceiver: Bool, senderLinkID: UUID, expectedGeneration: UInt64) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen && pair.receiverOpen
        else { return }

        var chunksToRetransmit: [(index: Int, control: Control)] = []
        let nextRto: UInt64
        let nextGen: UInt64

        if senderToReceiver {
            guard pair.s2r.t3Armed, pair.s2r.t3Generation == expectedGeneration else { return }
            guard !pair.s2r.unacked.isEmpty else {
                pair.s2r.t3Armed = false
                linksBySenderID[senderLinkID] = pair
                return
            }
            // RFC 4960 §6.3.3: exponential backoff on T3-rtx expiry up to RTO.Max.
            let expiredRto = pair.s2r.currentRtoMs
            pair.s2r.currentRtoMs = min(config.ctl.rtoMaxMs, pair.s2r.currentRtoMs * 2)
            let sortedIndices = pair.s2r.unacked.keys.sorted()
            for (pos, idx) in sortedIndices.enumerated() {
                guard var chunk = pair.s2r.unacked[idx], !chunk.acknowledgedByGap else { continue }
                // Retransmit the oldest unacked chunk and any chunk that has been in flight >= expiredRto.
                if pos > 0 && nowMs >= chunk.lastSentAtMs && (nowMs - chunk.lastSentAtMs) < expiredRto {
                    continue
                }
                chunk.retransmitted = true
                chunk.lastSentAtMs = nowMs
                chunk.gapReports = 0
                pair.s2r.unacked[idx] = chunk
                chunksToRetransmit.append((idx, chunk.control))
            }
            pair.s2r.t3Generation &+= 1
            nextGen = pair.s2r.t3Generation
            nextRto = pair.s2r.currentRtoMs
        } else {
            guard pair.r2s.t3Armed, pair.r2s.t3Generation == expectedGeneration else { return }
            guard !pair.r2s.unacked.isEmpty else {
                pair.r2s.t3Armed = false
                linksBySenderID[senderLinkID] = pair
                return
            }
            let expiredRto = pair.r2s.currentRtoMs
            pair.r2s.currentRtoMs = min(config.ctl.rtoMaxMs, pair.r2s.currentRtoMs * 2)
            let sortedIndices = pair.r2s.unacked.keys.sorted()
            for (pos, idx) in sortedIndices.enumerated() {
                guard var chunk = pair.r2s.unacked[idx], !chunk.acknowledgedByGap else { continue }
                if pos > 0 && nowMs >= chunk.lastSentAtMs && (nowMs - chunk.lastSentAtMs) < expiredRto {
                    continue
                }
                chunk.retransmitted = true
                chunk.lastSentAtMs = nowMs
                chunk.gapReports = 0
                pair.r2s.unacked[idx] = chunk
                chunksToRetransmit.append((idx, chunk.control))
            }
            pair.r2s.t3Generation &+= 1
            nextGen = pair.r2s.t3Generation
            nextRto = pair.r2s.currentRtoMs
        }
        linksBySenderID[senderLinkID] = pair

        scheduleCtlT3Rtx(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, generation: nextGen, afterMs: nextRto)

        for item in chunksToRetransmit {
            transmitCtlChunk(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, index: item.index, control: item.control)
        }
    }

    private func handleCtlChunkArrive(senderToReceiver: Bool, senderLinkID: UUID, index: Int, control: Control) {
        guard var pair = linksBySenderID[senderLinkID] else { return }
        guard senderToReceiver ? pair.receiverOpen : pair.senderOpen else { return }

        var ready: [(index: Int, control: Control)] = []
        var sendImmediateSack = false
        var armDelayedSackGen: UInt64?

        if senderToReceiver {
            if index < pair.s2r.nextDeliverIndex {
                // Duplicate of already-delivered chunk (e.g. lost SACK): immediately re-SACK (RFC 4960 §6.2).
                sendImmediateSack = true
            } else {
                if pair.s2r.received[index] == nil {
                    pair.s2r.received[index] = control
                }
                while let msg = pair.s2r.received.removeValue(forKey: pair.s2r.nextDeliverIndex) {
                    ready.append((pair.s2r.nextDeliverIndex, msg))
                    pair.s2r.nextDeliverIndex += 1
                }
                pair.s2r.unackedReceivedCount += 1
                let hasGap = !pair.s2r.received.isEmpty
                if hasGap || pair.s2r.unackedReceivedCount >= 2 || config.ctl.delayedAckMaxMs == 0 {
                    sendImmediateSack = true
                } else if !pair.s2r.delayedSackArmed {
                    pair.s2r.delayedSackArmed = true
                    pair.s2r.delayedSackGeneration &+= 1
                    armDelayedSackGen = pair.s2r.delayedSackGeneration
                }
            }
        } else {
            if index < pair.r2s.nextDeliverIndex {
                sendImmediateSack = true
            } else {
                if pair.r2s.received[index] == nil {
                    pair.r2s.received[index] = control
                }
                while let msg = pair.r2s.received.removeValue(forKey: pair.r2s.nextDeliverIndex) {
                    ready.append((pair.r2s.nextDeliverIndex, msg))
                    pair.r2s.nextDeliverIndex += 1
                }
                pair.r2s.unackedReceivedCount += 1
                let hasGap = !pair.r2s.received.isEmpty
                if hasGap || pair.r2s.unackedReceivedCount >= 2 || config.ctl.delayedAckMaxMs == 0 {
                    sendImmediateSack = true
                } else if !pair.r2s.delayedSackArmed {
                    pair.r2s.delayedSackArmed = true
                    pair.r2s.delayedSackGeneration &+= 1
                    armDelayedSackGen = pair.r2s.delayedSackGeneration
                }
            }
        }

        let rID = pair.receiverLinkID
        let rEpoch = pair.receiverEpoch
        let sEpoch = pair.senderEpoch
        linksBySenderID[senderLinkID] = pair

        if sendImmediateSack {
            sendCtlSack(forDirectionSenderToReceiver: senderToReceiver, senderLinkID: senderLinkID)
        } else if let sackGen = armDelayedSackGen {
            let delay = config.ctl.delayedAckMaxMs
            enqueue(at: nowMs + delay, priority: 1, kind: .custom { [weak self] in
                guard let self, let cur = self.linksBySenderID[senderLinkID] else { return }
                let stillArmed = senderToReceiver
                    ? (cur.s2r.delayedSackArmed && cur.s2r.delayedSackGeneration == sackGen)
                    : (cur.r2s.delayedSackArmed && cur.r2s.delayedSackGeneration == sackGen)
                if stillArmed {
                    self.sendCtlSack(forDirectionSenderToReceiver: senderToReceiver, senderLinkID: senderLinkID)
                }
            })
        }

        if senderToReceiver {
            if let rID {
                for item in ready {
                    guard linksBySenderID[senderLinkID]?.receiverOpen == true else { break }
                    if config.recordPacketTimelines, case let .state(seq, _, _, _, _) = item.control {
                        receiverStateDeliveryLog.append((nowMs, item.index, seq))
                    }
                    stepReceiver(.link(epoch: rEpoch, id: rID, .control(item.control)))
                }
            }
        } else {
            for item in ready {
                guard let curPair = linksBySenderID[senderLinkID], curPair.senderOpen else { break }
                if !curPair.senderCtlOpen {
                    // control-channel provenance adapter duty: retain ordered controls arriving before `.channelOpen` is published.
                    linksBySenderID[senderLinkID]?.pendingBeforeSenderCtlOpen.append(item)
                    continue
                }
                deliverControlToSender(senderLinkID: senderLinkID, sEpoch: sEpoch, item: item)
            }
        }
    }

    private func publishSenderChannelOpenAndFlush(senderLinkID: UUID, senderEpoch: UInt64) {
        guard var pair = linksBySenderID[senderLinkID], pair.senderOpen, !pair.senderCtlOpen else { return }
        pair.senderCtlOpen = true
        let pending = pair.pendingBeforeSenderCtlOpen
        pair.pendingBeforeSenderCtlOpen.removeAll()
        let scheduledClose = pair.applyingCloseAfterChannelOpen
        pair.applyingCloseAfterChannelOpen = nil
        linksBySenderID[senderLinkID] = pair

        stepSender(.link(epoch: senderEpoch, id: senderLinkID, .channelOpen))
        for item in pending {
            guard linksBySenderID[senderLinkID]?.senderOpen == true else { break }
            deliverControlToSender(senderLinkID: senderLinkID, sEpoch: senderEpoch, item: item)
        }
        if let (closeDelayMs, closeFailure) = scheduledClose,
           linksBySenderID[senderLinkID]?.senderOpen == true
        {
            enqueue(at: nowMs + closeDelayMs, priority: 1, kind: .custom { [weak self] in
                guard let self,
                      let cur = self.linksBySenderID[senderLinkID],
                      cur.senderOpen
                else { return }
                self.stepSender(.link(epoch: cur.senderEpoch, id: senderLinkID, .closed(closeFailure)))
            })
        }
    }

    private func deliverControlToSender(senderLinkID: UUID, sEpoch: UInt64, item: (index: Int, control: Control)) {
        guard linksBySenderID[senderLinkID]?.senderOpen == true else { return }
        if sender.state.wanted,
           sEpoch == sender.state.epoch,
           linksBySenderID[senderLinkID]?.senderCtlOpen == true,
           let sSlot = (sender.state.active?.id == senderLinkID ? sender.state.active : (sender.state.staged?.id == senderLinkID ? sender.state.staged : nil)),
           sSlot.channel
        {
            if sSlot.phase == .applying && !sSlot.committed {
                // Record authenticated control receipts during `.applying`; do NOT count
                // as an effective revocation until `.applied(.success)` commits the link.
                linksBySenderID[senderLinkID]?.applyingBufferedControls.append(
                    (control: item.control, receivedAtMs: nowMs, epoch: sEpoch, revision: sSlot.revision)
                )
                if case let .bye(seq, reason) = item.control,
                   reason == "revoked",
                   seq > 0,
                   sSlot.revision == sender.state.revision
                {
                    observedApplyingRevokedByeReceiptCount += 1
                } else if case let .health(seq, ack, rx, selected, output) = item.control,
                          seq > 0
                {
                    observedApplyingHealthReceipts.append(
                        ApplyingHealthReceipt(
                            linkID: senderLinkID,
                            seq: seq,
                            ack: ack,
                            rx: rx,
                            selected: selected,
                            output: output,
                            receivedAtMs: nowMs
                        )
                    )
                }
            } else if sSlot.committed,
                      case let .bye(seq, reason) = item.control,
                      reason == "revoked",
                      seq > 0,
                      sSlot.revision == sender.state.revision,
                      seq > sSlot.seen
            {
                deliveredAuthenticatedRevokedByeCount += 1
                if firstAuthenticatedRevokedByeDeliveredAtMs == nil {
                    firstAuthenticatedRevokedByeDeliveredAtMs = nowMs
                }
            }
        }
        let reportBefore = sender.state.alarm(kind: .report, link: senderLinkID)
        stepSender(.link(epoch: sEpoch, id: senderLinkID, .control(item.control)))
        if config.recordPacketTimelines, case let .health(seq, _, _, _, _) = item.control {
            let reportAfter = sender.state.alarm(kind: .report, link: senderLinkID)
            let renewed = (reportAfter != nil && reportAfter != reportBefore)
            senderHealthDeliveryLog.append(
                SenderHealthDeliveryRecord(
                    timeMs: nowMs,
                    senderLinkID: senderLinkID,
                    messageIndex: item.index,
                    seq: seq,
                    wasQualifyingRenewal: renewed
                )
            )
        }
    }

    private func sendCtlSack(forDirectionSenderToReceiver senderToReceiver: Bool, senderLinkID: UUID) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen && pair.receiverOpen
        else { return }

        let cumAck: Int
        let gapAcked: Set<Int>

        if senderToReceiver {
            pair.s2r.unackedReceivedCount = 0
            pair.s2r.delayedSackArmed = false
            pair.s2r.delayedSackGeneration &+= 1
            cumAck = pair.s2r.nextDeliverIndex - 1
            gapAcked = Set(pair.s2r.received.keys)
        } else {
            pair.r2s.unackedReceivedCount = 0
            pair.r2s.delayedSackArmed = false
            pair.r2s.delayedSackGeneration &+= 1
            cumAck = pair.r2s.nextDeliverIndex - 1
            gapAcked = Set(pair.r2s.received.keys)
        }
        linksBySenderID[senderLinkID] = pair

        // SACK travels in the opposite direction of the DATA chunks it acknowledges.
        if senderToReceiver {
            if faults.dropReceiverToSenderAll || faults.dropReceiverToSenderCtl { return }
        } else {
            if faults.dropSenderToReceiverAll || faults.dropSenderToReceiverCtl { return }
        }

        let transit = networkTransitMs()
        let arrival = nowMs + transit
        guard !pair.mediaPathDead && packetSurvives(at: nowMs, arrivalMs: arrival) else { return }

        enqueue(at: arrival, priority: 1, kind: .custom { [weak self] in
            self?.handleCtlSackArrive(
                forDirectionSenderToReceiver: senderToReceiver,
                senderLinkID: senderLinkID,
                cumAck: cumAck,
                gapAcked: gapAcked
            )
        })
    }

    private func applySack(
        to dir: inout SctpDirectionState,
        cumAck: Int,
        gapAcked: Set<Int>
    ) -> (fastRetransmits: [(index: Int, control: Control)], rearmT3: (gen: UInt64, rto: UInt64)?) {
        var advancedCumAck = false
        var rttSample: UInt64?

        if cumAck > dir.cumAckedUpTo {
            for idx in (dir.cumAckedUpTo + 1)...cumAck {
                if let chunk = dir.unacked.removeValue(forKey: idx) {
                    // RFC 4960 §6.3.1 / Karn's algorithm: never measure RTT on retransmitted chunks
                    // or chunks previously acknowledged via a Gap Ack Block.
                    if !chunk.retransmitted && !chunk.acknowledgedByGap && nowMs >= chunk.firstSentAtMs {
                        rttSample = max(UInt64(1), nowMs - chunk.firstSentAtMs)
                    }
                }
            }
            dir.cumAckedUpTo = cumAck
            advancedCumAck = true
        }

        // Gap-ACK handling & RFC 4960 §7.2.4 HTNA (Highest TSN Newly Acknowledged) fast retransmit.
        var fastRetransmits: [(Int, Control)] = []
        var highestNewlyAcked: Int = advancedCumAck ? cumAck : -1
        for idx in gapAcked.sorted() {
            if var chunk = dir.unacked[idx], !chunk.acknowledgedByGap {
                chunk.acknowledgedByGap = true
                dir.unacked[idx] = chunk
                if !chunk.retransmitted && nowMs >= chunk.firstSentAtMs {
                    rttSample = max(UInt64(1), nowMs - chunk.firstSentAtMs)
                }
                if idx > highestNewlyAcked {
                    highestNewlyAcked = idx
                }
            }
        }

        if let sample = rttSample, config.ctl.fixedBaseRtoMs == nil {
            // RFC 4960 §6.3.1 / WebRTC dcSCTP RetransmissionTimeout update.
            if dir.srttMs == 0 {
                dir.srttMs = sample
                dir.rttvarMs = max(UInt64(1), sample / 2)
            } else {
                let diff = sample > dir.srttMs ? (sample - dir.srttMs) : (dir.srttMs - sample)
                dir.rttvarMs = (3 * dir.rttvarMs + diff) / 4
                dir.srttMs = (7 * dir.srttMs + sample) / 8
            }
            let rawRto = dir.srttMs + max(config.ctl.minRttVarianceMs, 4 * dir.rttvarMs)
            dir.baseRtoMs = min(config.ctl.rtoMaxMs, max(config.ctl.rtoMinMs, rawRto))
        }

        if advancedCumAck {
            dir.currentRtoMs = dir.baseRtoMs
        }

        if highestNewlyAcked > dir.cumAckedUpTo {
            for idx in dir.unacked.keys.sorted() where idx > dir.cumAckedUpTo && idx < highestNewlyAcked && !gapAcked.contains(idx) {
                guard var chunk = dir.unacked[idx], !chunk.acknowledgedByGap else { continue }
                chunk.gapReports += 1
                if config.ctl.enableFastRetransmit && chunk.gapReports >= config.ctl.fastRetransmitGapThreshold {
                    chunk.gapReports = 0
                    chunk.retransmitted = true
                    chunk.lastSentAtMs = nowMs
                    fastRetransmits.append((idx, chunk.control))
                }
                dir.unacked[idx] = chunk
            }
        }

        // T3-rtx timer management (RFC 4960 §6.3.2).
        var rearmT3: (UInt64, UInt64)?
        if dir.unacked.isEmpty {
            dir.t3Armed = false
            dir.t3Generation &+= 1
        } else if advancedCumAck {
            dir.t3Armed = true
            dir.t3Generation &+= 1
            rearmT3 = (dir.t3Generation, dir.currentRtoMs)
        }
        return (fastRetransmits, rearmT3)
    }

    private func handleCtlSackArrive(
        forDirectionSenderToReceiver senderToReceiver: Bool,
        senderLinkID: UUID,
        cumAck: Int,
        gapAcked: Set<Int>
    ) {
        guard var pair = linksBySenderID[senderLinkID],
              pair.senderOpen && pair.receiverOpen
        else { return }

        let result: (fastRetransmits: [(index: Int, control: Control)], rearmT3: (gen: UInt64, rto: UInt64)?)
        if senderToReceiver {
            result = applySack(to: &pair.s2r, cumAck: cumAck, gapAcked: gapAcked)
        } else {
            result = applySack(to: &pair.r2s, cumAck: cumAck, gapAcked: gapAcked)
        }
        linksBySenderID[senderLinkID] = pair

        if let rearm = result.rearmT3 {
            scheduleCtlT3Rtx(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, generation: rearm.gen, afterMs: rearm.rto)
        }
        for item in result.fastRetransmits {
            transmitCtlChunk(senderToReceiver: senderToReceiver, senderLinkID: senderLinkID, index: item.index, control: item.control)
        }
    }

    // MARK: - Unreliable 20 ms Audio RTP & Modelled Receiver Playout Stage

    private func nextOutputPullMs(atOrAfter t: UInt64) -> UInt64 {
        let period = max(UInt64(1), config.playout.outputPullIntervalMs)
        let phase = outputPullPhaseMs % period
        let rem = t % period
        if rem <= phase {
            return t + (phase - rem)
        } else {
            return t + (period - rem) + phase
        }
    }

    private func feedPlayoutStage(linkID: UUID, markerID: UInt64, createdAtMs: UInt64) {
        guard !config.playout.dropAllPlayoutOutput,
              receiver.routedLinkID == linkID,
              playoutLinkID == linkID,
              receiver.state.output == .running
        else { return }
        if let cutoff = config.playout.dropFramesCreatedAfterMs, createdAtMs > cutoff {
            return
        }

        // Drop frames that arrive strictly after a newer marker has already been pulled on this route.
        guard markerID > lastPulledMarkerIDOnRoute else { return }

        // Ordered per-route playout queue with a stream presentation clock:
        // 1. Apply NetEq jitter buffer + initial priming to the stream timeline on the first frame of this route.
        // 2. Advance subsequent frames along that primed timeline by exact frame duration (createdAtMs delta).
        // 3. Pull frames in strictly increasing marker order on the 10 ms AUHAL / FineAudioBuffer cadence.
        // 4. Add BlackHole device output buffer (~14 ms).
        let decodeReadyMs = nowMs + config.playout.opusDecodeMs
        let targetPullMs: UInt64
        if let baseCreated = playoutStreamBaseCreatedAtMs, let basePull = playoutStreamBasePullMs {
            let frameOffset = createdAtMs >= baseCreated ? (createdAtMs - baseCreated) : 0
            let timelinePull = basePull + frameOffset
            targetPullMs = max(timelinePull, nextOutputPullMs(atOrAfter: decodeReadyMs))
        } else {
            let initialTargetDelay = config.playout.baseJitterBufferMs
                + config.playout.jitterTargetMultiplier * config.jitterMs
                + config.playout.initialPrimeMs
            let firstPull = nextOutputPullMs(atOrAfter: nowMs + initialTargetDelay + config.playout.opusDecodeMs)
            playoutStreamBaseCreatedAtMs = createdAtMs
            playoutStreamBasePullMs = firstPull
            targetPullMs = firstPull
        }

        playoutQueue[markerID] = QueuedPlayoutFrame(
            markerID: markerID,
            createdAtMs: createdAtMs,
            decodeReadyMs: decodeReadyMs,
            targetPullMs: targetPullMs
        )

        let rGen = currentRouteGeneration
        let pGen = playoutGeneration
        let oGen = outputGeneration
        enqueue(at: targetPullMs, priority: 1, kind: .custom { [weak self] in
            self?.drainPlayoutQueue(
                linkID: linkID,
                expectedRouteGen: rGen,
                expectedPlayoutGen: pGen,
                expectedOutputGen: oGen
            )
        })
    }

    private func drainPlayoutQueue(
        linkID: UUID,
        expectedRouteGen: UInt64,
        expectedPlayoutGen: UInt64,
        expectedOutputGen: UInt64
    ) {
        guard currentRouteGeneration == expectedRouteGen,
              playoutGeneration == expectedPlayoutGen,
              outputGeneration == expectedOutputGen,
              receiver.routedLinkID == linkID,
              playoutLinkID == linkID,
              receiver.state.output == .running
        else { return }

        // Drain frames ready at or before nowMs in strictly increasing markerID order.
        let orderedIDs = playoutQueue.keys.sorted()
        for mID in orderedIDs {
            guard let frame = playoutQueue[mID] else { continue }
            guard frame.targetPullMs <= nowMs && frame.decodeReadyMs <= nowMs else {
                // Keep head-of-line order: do not pull a later marker before an earlier ready-soon marker
                // unless the later marker has reached its own presentation deadline.
                continue
            }
            playoutQueue.removeValue(forKey: mID)
            guard mID > lastPulledMarkerIDOnRoute else { continue }

            let pullTime = max(nowMs, lastPulledTimeOnRouteMs)
            lastPulledMarkerIDOnRoute = mID
            lastPulledTimeOnRouteMs = pullTime

            let audibleAtMs = pullTime + config.playout.deviceOutputBufferMs
            let frameCreatedAt = frame.createdAtMs
            enqueue(at: audibleAtMs, priority: 1, kind: .custom { [weak self] in
                guard let self,
                      self.outputGeneration == expectedOutputGen,
                      self.receiver.state.output == .running
                else { return }
                let matchesCurrentRoute = (
                    self.playoutGeneration == expectedPlayoutGen
                        && self.currentRouteGeneration == expectedRouteGen
                        && self.receiver.routedLinkID == linkID
                )
                if matchesCurrentRoute {
                    if mID <= self.lastAudibleMarkerIDOnRoute || self.nowMs < self.lastAudibleTimeOnRouteMs {
                        self.playoutOrderViolations += 1
                    }
                    self.lastAudibleMarkerIDOnRoute = mID
                    self.lastAudibleTimeOnRouteMs = self.nowMs
                    if let healAtMs = self.postHealOriginMs, frameCreatedAt > healAtMs {
                        let key = RouteGenerationKey(linkID: linkID, routeGeneration: expectedRouteGen)
                        self.postHealAudibleMarkersByRoute[key, default: 0] += 1
                    }
                }
                self.totalAudibleAudioMarkers += 1
                self.audibleSilenceTracker.recordMarker(at: self.nowMs)
                if self.config.recordPacketTimelines {
                    self.audibleMarkerExits.append(
                        AudibleMarkerRecord(
                            audibleMs: self.nowMs,
                            linkID: linkID,
                            routeGeneration: expectedRouteGen,
                            markerID: mID,
                            createdAtMs: frameCreatedAt
                        )
                    )
                }
            })
        }
    }

    private func handleRTPTick(senderLinkID: UUID) {
        guard let pair = linksBySenderID[senderLinkID], pair.senderOpen, pair.senderGatedOpen else { return }
        // Schedule next 20 ms frame regardless of capture pause (when paused, no packet is sent).
        enqueue(at: nowMs + 20, priority: 1, kind: .rtpTick(senderLinkID: senderLinkID))

        let sState = sender.state
        guard sState.wanted, sState.capture == .running else { return }

        // Verify sender slot is actually verified whenever audio leaves!
        let sSlot = (sState.active?.id == senderLinkID) ? sState.active : (sState.staged?.id == senderLinkID ? sState.staged : nil)
        if sSlot?.isVerified != true {
            audioBeforeVerificationViolations += 1
        }
        totalSenderAudioRTPSent &+= 1

        guard pair.receiverOpen, !pair.mediaPathDead, !faults.dropSenderToReceiverAll, !faults.dropAudioRTP, let rID = pair.receiverLinkID else { return }
        let markerID = nextAudioMarkerID
        nextAudioMarkerID &+= 1
        let createdAtMs = nowMs
        let wireSendMs = nowMs + config.playout.opusEncodeMs
        let transit = networkTransitMs()
        let arrival = wireSendMs + transit
        guard packetSurvives(at: wireSendMs, arrivalMs: arrival) else { return }

        enqueue(at: arrival, priority: 1, kind: .custom { [weak self] in
            guard let self, var p = self.linksBySenderID[senderLinkID], p.receiverOpen else { return }
            p.receiverRx &+= 1
            let rx = p.receiverRx
            self.linksBySenderID[senderLinkID] = p
            self.stepReceiver(.link(epoch: p.receiverEpoch, id: rID, .packets(rx)))
            if self.receiver.routedLinkID == rID {
                self.totalRoutedAudioPackets += 1
                self.routedSilenceTracker.recordMarker(at: self.nowMs)
                if self.config.recordPacketTimelines {
                    self.routedPacketArrivals.append(
                        RoutedPacketRecord(
                            arrivalMs: self.nowMs,
                            linkID: rID,
                            routeGeneration: self.currentRouteGeneration,
                            markerID: markerID,
                            createdAtMs: createdAtMs
                        )
                    )
                }
                self.feedPlayoutStage(linkID: rID, markerID: markerID, createdAtMs: createdAtMs)
            }
        })
    }

    // MARK: - Global Invariant Checks

    private func checkInvariants() {
        let sState = sender.state
        let rState = receiver.state
        let routed = receiver.routedLinkID

        // 1. Track initial connection timestamp, needless recovery entries, and receiver stalls.
        if initialConnectedAtMs == nil && sState.wanted && sState.active?.healthy == true {
            initialConnectedAtMs = nowMs
        }
        let nowSeeking = sState.wanted && sState.seekingSince != nil
        if initialConnectedAtMs != nil && !wasSeeking && nowSeeking {
            needlessRecoveryEntries += 1
        }
        wasSeeking = nowSeeking

        let nowStalled = (rState.active?.phase == .stalled)
        if !receiverWasStalled && nowStalled {
            receiverStallCount += 1
        }
        receiverWasStalled = nowStalled

        let nowControlDelayed = rState.active.map { receiver.controlDelayedLinks.contains($0.id) } ?? false
        if !receiverWasControlDelayed && nowControlDelayed {
            receiverControlDelayedCount += 1
        }
        receiverWasControlDelayed = nowControlDelayed

        // 2. Never two routes at once, and routed link matches verified active receiving link.
        if activeRoutes.count > 1 || activeRoutes.first != routed {
            routeInvariantViolations += 1
        }
        if let r = routed {
            guard let active = rState.active,
                  active.id == r,
                  active.phase == .receiving,
                  active.isVerified,
                  !rState.asleep
            else {
                audioBeforeVerificationViolations += 1
                return
            }
        }
        // 3. Cross-machine Invariant (b): Sender must not treat a link as healthy beyond
        //    the 3,000 ms deadlines when Mac does not select it (accounting explicitly
        //    for in-flight selected reports sent while Mac was still selected).
        if let sActive = sState.active, sActive.healthy {
            if let ledgerActive = senderInvariantChecker.active, ledgerActive.id == sActive.id {
                if let lastSel = ledgerActive.lastSelectedHealthMs, nowMs >= lastSel {
                    maxSenderHealthyPastQualifyingReportMs = max(maxSenderHealthyPastQualifyingReportMs, nowMs - lastSel)
                }
                if sState.capture == .running, let audAnchor = ledgerActive.lastAudioWatchdogAnchorMs, nowMs >= audAnchor {
                    maxSenderHealthyPastQualifyingAudioMs = max(maxSenderHealthyPastQualifyingAudioMs, nowMs - audAnchor)
                }
            }
            let macSelectedSameLink: Bool
            if let rID = linksBySenderID[sActive.id]?.receiverLinkID,
               receiverInvariantChecker.isLinkSelectedInLedger(rID)
            {
                macSelectedSameLink = true
            } else {
                macSelectedSameLink = false
            }
            if macSelectedSameLink {
                senderHealthyWhileMacUnselectedAnchorMs = nil
            } else {
                if let anchor = senderHealthyWhileMacUnselectedAnchorMs {
                    if nowMs >= anchor {
                        let dur = nowMs - anchor
                        maxSenderHealthyWhileMacUnselectedMs = max(maxSenderHealthyWhileMacUnselectedMs, dur)
                    }
                } else {
                    senderHealthyWhileMacUnselectedAnchorMs = nowMs
                }
            }
        } else {
            senderHealthyWhileMacUnselectedAnchorMs = nil
        }
    }

    // MARK: - End-of-Run Assertions

    func safetyInvariantFailure() -> String? {
        if maxSimultaneousRoutes > 1 { return "More than one route active at once!" }
        if routeInvariantViolations != 0 { return "Route transition invariant violated!" }
        if audioBeforeVerificationViolations != 0 { return "Audio/gate/route observed before verification!" }
        if playoutOrderViolations != 0 { return "Playout emitted out-of-order audio markers!" }
        if let v = firstInvariantViolation { return "Machine invariant violated: \(v)" }
        if maxSenderHealthyWhileMacUnselectedMs > Timing.senderReportDeadlineMs {
            return "Cross-machine Invariant (b): Sender stayed healthy > 3000 ms while Mac did not select it (\(maxSenderHealthyWhileMacUnselectedMs) ms)"
        }
        if maxSenderHealthyPastQualifyingReportMs > Timing.senderReportDeadlineMs {
            return "Cross-machine Invariant (b): Sender stayed healthy > 3000 ms past last qualifying selected report (\(maxSenderHealthyPastQualifyingReportMs) ms)"
        }
        if maxSenderHealthyPastQualifyingAudioMs > Timing.senderAudioDeadlineMs {
            return "Cross-machine Invariant (b): Running Sender stayed healthy > 3000 ms past last qualifying audio advance/resume (\(maxSenderHealthyPastQualifyingAudioMs) ms)"
        }
        return nil
    }

    func healthyConnectedFailure() -> String? {
        if let v = safetyInvariantFailure() { return v }
        if !sender.isConnected { return "Sender should end connected" }
        if sender.isSeeking { return "Sender should not still be seeking" }
        if sender.state.staged != nil { return "Sender should have no leftover staged link" }
        if receiver.state.active?.phase != .receiving { return "Receiver should end receiving" }
        if receiver.routedLinkID != receiver.state.active?.id { return "Receiver active link should be routed" }
        if receiver.state.staged != nil { return "Receiver should have no leftover staged link" }
        if receiver.state.output != .running { return "Receiver output should be running" }
        if sender.state.active?.session != receiver.state.active?.session { return "Sender and Receiver should agree on session" }
        if (receiver.state.active?.rx ?? 0) == 0 { return "Receiver should have received audio packets" }
        if totalAudibleAudioMarkers == 0 { return "Receiver playout should have produced audible markers" }
        return nil
    }

    func assertSafetyInvariants(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(maxSimultaneousRoutes, 1, "More than one route active at once!", file: file, line: line)
        XCTAssertEqual(routeInvariantViolations, 0, "Route transition invariant violated!", file: file, line: line)
        XCTAssertEqual(audioBeforeVerificationViolations, 0, "Audio/gate/route observed before verification!", file: file, line: line)
        XCTAssertEqual(playoutOrderViolations, 0, "Playout emitted out-of-order audio markers!", file: file, line: line)
        XCTAssertNil(firstInvariantViolation, "Machine invariant violated: \(firstInvariantViolation ?? "")", file: file, line: line)
        XCTAssertLessThanOrEqual(
            maxSenderHealthyWhileMacUnselectedMs,
            Timing.senderReportDeadlineMs,
            "Cross-machine Invariant (b): Sender stayed healthy > 3000 ms while Mac did not select it",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            maxSenderHealthyPastQualifyingReportMs,
            Timing.senderReportDeadlineMs,
            "Cross-machine Invariant (b): Sender stayed healthy > 3000 ms past last qualifying selected report",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            maxSenderHealthyPastQualifyingAudioMs,
            Timing.senderAudioDeadlineMs,
            "Cross-machine Invariant (b): Running Sender stayed healthy > 3000 ms past last qualifying audio advance/resume",
            file: file,
            line: line
        )
    }

    func assertHealthyConnected(file: StaticString = #filePath, line: UInt = #line) {
        assertSafetyInvariants(file: file, line: line)
        XCTAssertTrue(sender.isConnected, "Sender should end connected", file: file, line: line)
        XCTAssertFalse(sender.isSeeking, "Sender should not still be seeking", file: file, line: line)
        XCTAssertNil(sender.state.staged, "Sender should have no leftover staged link", file: file, line: line)
        XCTAssertEqual(receiver.state.active?.phase, .receiving, "Receiver should end receiving", file: file, line: line)
        XCTAssertEqual(receiver.routedLinkID, receiver.state.active?.id, "Receiver active link should be routed", file: file, line: line)
        XCTAssertNil(receiver.state.staged, "Receiver should have no leftover staged link", file: file, line: line)
        XCTAssertEqual(receiver.state.output, .running, "Receiver output should be running", file: file, line: line)
        XCTAssertEqual(sender.state.active?.session, receiver.state.active?.session, "Sender and Receiver should agree on session", file: file, line: line)
        XCTAssertGreaterThan(receiver.state.active?.rx ?? 0, 0, "Receiver should have received audio packets", file: file, line: line)
        XCTAssertGreaterThan(totalAudibleAudioMarkers, 0, "Receiver playout should have produced audible markers", file: file, line: line)
    }
}

extension TwoMachineSimulatorBase where S == SenderMachine, R == ReceiverMachine {
    convenience init(seed: UInt64, config: NetworkConfig) {
        self.init(seed: seed, config: config, sender: SenderMachine(), receiver: ReceiverMachine())
    }
}

// MARK: - Simulation Test Suite

final class TwoMachineSimulationTests: XCTestCase {
    private static var isLongExploreEnabled: Bool {
        let env = ProcessInfo.processInfo.environment["MICLINK_LONG_EXPLORE"]
        return env == "1" || env?.lowercased() == "true"
    }

    private static func percentile(_ sorted: [UInt64], p: Double) -> UInt64 {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))
        return sorted[idx]
    }

    private struct RecoveryBreakdown {
        let audibleMs: UInt64
        let routedMs: UInt64
        let tunnelDelayMs: UInt64
        let connectMs: UInt64
        let connectWaitMs: UInt64
        let tcpHandshakeMs: UInt64
        let helloChallengeMs: UInt64
        let handshakeMs: UInt64
        let playoutMs: UInt64
        let usedNewLink: Bool
        let winningConnectIndex: Int
        let seed: UInt64
    }

    private func runBlackoutMatrix(
        rttLabel: String,
        oneWayDelayMs: UInt64,
        jitterMs: UInt64,
        seedBaseOffset: UInt64
    ) {
        let seedCount: UInt64 = 100
        let tunnelDelaysMs: [UInt64] = [0, 800, 2_000, 4_000]
        let scenarios: [(label: String, killOldLink: Bool, seedOffset: UInt64)] = [
            ("old-link-survives", false, seedBaseOffset),
            ("new-link-needed", true, seedBaseOffset + 50_000),
        ]

        struct SeedOutcome {
            var failures: [String] = []
            var breakdown: RecoveryBreakdown? = nil
            var routedElapsed: UInt64? = nil
            var senderConnectedAfter: UInt64? = nil
        }

        final class WorkerBucket: @unchecked Sendable {
            var results: [SeedOutcome] = []
        }

        let workers = max(1, min(12, ProcessInfo.processInfo.activeProcessorCount))
        let totalSeeds = Int(seedCount)
        let chunkSize = (totalSeeds + workers - 1) / workers

        for delayMs in tunnelDelaysMs {
            for scenario in scenarios {
                let buckets = (0..<workers).map { _ in WorkerBucket() }
                let label = scenario.label
                let killOld = scenario.killOldLink
                let seedOffset = scenario.seedOffset

                DispatchQueue.concurrentPerform(iterations: workers) { w in
                    let start = w * chunkSize
                    let end = min(totalSeeds, start + chunkSize)
                    guard start < end else { return }
                    let bucket = buckets[w]
                    bucket.results.reserveCapacity(end - start)

                    for idx in start..<end {
                        let seed = UInt64(idx + 1)
                        var out = SeedOutcome()

                        // Keep the exact blackout schedule from the baseline model (10,000 ms physical outage).
                        let blackoutStart: UInt64 = 10_000 + (seed - 1) * 20
                        let networkReturn: UInt64 = blackoutStart + 10_000
                        let tunnelReturn: UInt64 = networkReturn + delayMs

                        var config = NetworkConfig()
                        config.oneWayDelayMs = oneWayDelayMs
                        config.jitterMs = jitterMs
                        config.lossRate = 0.0
                        config.blackouts = [
                            BlackoutWindow(
                                startMs: blackoutStart,
                                networkReturnMs: networkReturn,
                                tunnelReturnDelayMs: delayMs
                            ),
                        ]

                        let sim = TwoMachineSimulator(seed: seedOffset + delayMs + seed, config: config)
                        sim.bootBoth()

                        sim.run(until: blackoutStart + 100)
                        if sim.initialConnectedAtMs == nil {
                            out.failures.append("Seed \(seed) failed initial connect")
                        }
                        let oldSession = sim.sender.state.active?.session
                        if killOld {
                            sim.killCurrentMediaPaths()
                        }

                        // Advance to physical network restoration (measurement origin).
                        sim.run(until: networkReturn)
                        sim.markHealPoint(at: networkReturn)
                        let preReturnRoutedCount = sim.routedPacketArrivals.count
                        let preReturnAudibleCount = sim.audibleMarkerExits.count

                        // Advance in 50 ms increments up to 20 s after physical network return.
                        var firstSenderConnectedAfter: UInt64?
                        var t = networkReturn
                        while t < networkReturn + 20_000 {
                            t += 50
                            sim.run(until: t)
                            if firstSenderConnectedAfter == nil && sim.sender.isConnected {
                                firstSenderConnectedAfter = sim.nowMs - networkReturn
                            }
                        }

                        if let err = sim.healthyConnectedFailure() {
                            out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs) \(label): \(err)")
                        }
                        if sim.maxObservedPendingConnections > Timing.maxPendingConnectionsPerSource {
                            out.failures.append("Seed \(seed): maxObservedPendingConnections \(sim.maxObservedPendingConnections) > \(Timing.maxPendingConnectionsPerSource)")
                        }
                        if let activeID = sim.receiver.routedLinkID {
                            let freshCount = sim.postHealAudibleMarkerCount(linkID: activeID, routeGeneration: sim.currentRouteGeneration)
                            if freshCount < 6 {
                                out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs) \(label): expected >= 6 fresh post-restoration audible markers on active route generation (got \(freshCount))")
                            }
                        }
                        if killOld && sim.sender.state.active?.session == oldSession {
                            out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs): should have replaced dead link A with new link B")
                        }

                        // Routed-packet arrival (first post-restoration marker created strictly after networkReturn
                        // reaching routed Receiver link).
                        let postRouted = sim.routedPacketArrivals.dropFirst(preReturnRoutedCount)
                            .filter { $0.arrivalMs >= networkReturn && $0.createdAtMs > networkReturn }
                        guard let firstRouted = postRouted.first else {
                            out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs) \(label): no post-restoration routed RTP arrival")
                            bucket.results.append(out)
                            continue
                        }
                        let routedElapsed = firstRouted.arrivalMs - networkReturn
                        if routedElapsed < delayMs {
                            out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs) \(label): media arrived before tunnel returned")
                        }
                        out.routedElapsed = routedElapsed

                        // Audible audio (first post-restoration marker created strictly after networkReturn exiting
                        // modelled playout stage on its matching route generation).
                        let postAudible = Array(
                            sim.audibleMarkerExits.dropFirst(preReturnAudibleCount)
                                .filter { $0.audibleMs >= networkReturn && $0.createdAtMs > networkReturn }
                        )
                        guard let firstAudible = postAudible.first else {
                            out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs) \(label): no post-restoration audible marker")
                            bucket.results.append(out)
                            continue
                        }
                        for pIdx in 1..<postAudible.count
                            where postAudible[pIdx].linkID == postAudible[pIdx - 1].linkID
                            && postAudible[pIdx].routeGeneration == postAudible[pIdx - 1].routeGeneration
                        {
                            if postAudible[pIdx].markerID <= postAudible[pIdx - 1].markerID {
                                out.failures.append("Seed \(seed): out-of-order audible markerID")
                            }
                            if postAudible[pIdx].audibleMs < postAudible[pIdx - 1].audibleMs {
                                out.failures.append("Seed \(seed): decreasing audible timestamp")
                            }
                        }
                        guard let matchedRouted = postRouted.first(where: {
                            $0.linkID == firstAudible.linkID
                                && $0.routeGeneration == firstAudible.routeGeneration
                                && $0.markerID == firstAudible.markerID
                        }) else {
                            out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs) \(label): audible marker \(firstAudible.markerID) has no matching routed record on routeGen \(firstAudible.routeGeneration)")
                            bucket.results.append(out)
                            continue
                        }

                        let audibleElapsed = firstAudible.audibleMs - networkReturn
                        if audibleElapsed <= matchedRouted.arrivalMs - networkReturn {
                            out.failures.append("Seed \(seed): Audible playout exit must strictly follow its own routed-packet arrival")
                        }

                        // Compute exact additive stage breakdown for the matched marker:
                        // tunnelDelay + connect + handshake + playout == audibleElapsed.
                        let playoutMs = firstAudible.audibleMs - matchedRouted.arrivalMs
                        let stats = sim.linkStats(forReceiverLinkID: matchedRouted.linkID)
                        let usedNewLink = (stats?.openedAtMs ?? 0) >= tunnelReturn
                        let connectMs: UInt64
                        let connectWaitMs: UInt64
                        let tcpHandshakeMs: UInt64
                        let helloChallengeMs: UInt64
                        let handshakeMs: UInt64
                        let winningIdx: Int
                        if usedNewLink, let st = stats, let openedAt = st.openedAtMs {
                            connectMs = openedAt - tunnelReturn
                            let synSend = max(tunnelReturn, st.winningSynActualSendMs ?? tunnelReturn)
                            connectWaitMs = synSend - tunnelReturn
                            let tcpDone = st.tcpConnectedAtMs ?? synSend
                            tcpHandshakeMs = tcpDone >= synSend ? (tcpDone - synSend) : 0
                            helloChallengeMs = openedAt >= tcpDone ? (openedAt - tcpDone) : 0
                            handshakeMs = matchedRouted.arrivalMs >= openedAt ? (matchedRouted.arrivalMs - openedAt) : 0
                            winningIdx = st.winningConnectIndex ?? -1
                        } else {
                            connectMs = 0
                            connectWaitMs = 0
                            tcpHandshakeMs = 0
                            helloChallengeMs = 0
                            handshakeMs = matchedRouted.arrivalMs - tunnelReturn
                            winningIdx = -1
                        }
                        if delayMs + connectMs + handshakeMs + playoutMs != audibleElapsed {
                            out.failures.append("Seed \(seed): additive breakdown mismatch")
                        }

                        out.breakdown = RecoveryBreakdown(
                            audibleMs: audibleElapsed,
                            routedMs: routedElapsed,
                            tunnelDelayMs: delayMs,
                            connectMs: connectMs,
                            connectWaitMs: connectWaitMs,
                            tcpHandshakeMs: tcpHandshakeMs,
                            helloChallengeMs: helloChallengeMs,
                            handshakeMs: handshakeMs,
                            playoutMs: playoutMs,
                            usedNewLink: usedNewLink,
                            winningConnectIndex: winningIdx,
                            seed: seed
                        )

                        if let conn = firstSenderConnectedAfter {
                            out.senderConnectedAfter = conn
                        } else {
                            out.failures.append("Seed \(seed) rtt=\(rttLabel) delay=\(delayMs) \(label): sender never reconnected")
                        }

                        bucket.results.append(out)
                    }
                }

                var breakdowns: [RecoveryBreakdown] = []
                var routedPacketArrivalMs: [UInt64] = []
                var senderConnectedMs: [UInt64] = []
                for bucket in buckets {
                    for out in bucket.results {
                        for msg in out.failures {
                            XCTFail(msg)
                        }
                        if let b = out.breakdown { breakdowns.append(b) }
                        if let r = out.routedElapsed { routedPacketArrivalMs.append(r) }
                        if let c = out.senderConnectedAfter { senderConnectedMs.append(c) }
                    }
                }

                let sortedBreakdowns = breakdowns.sorted { $0.audibleMs < $1.audibleMs }
                let sortedAudible = sortedBreakdowns.map(\.audibleMs)
                let sortedRouted = routedPacketArrivalMs.sorted()
                let sortedConn = senderConnectedMs.sorted()
                let audibleP50 = Self.percentile(sortedAudible, p: 0.50)
                let audibleP95 = Self.percentile(sortedAudible, p: 0.95)
                let audibleMax = sortedAudible.last ?? 0
                let routedP50 = Self.percentile(sortedRouted, p: 0.50)
                let routedP95 = Self.percentile(sortedRouted, p: 0.95)
                let routedMax = sortedRouted.last ?? 0
                let breaks5sP50 = audibleP50 > 5_000
                let breaks5sP95 = audibleP95 > 5_000
                let breaks5sMax = audibleMax > 5_000
                print(
                    "[SIM-METRIC] blackout_matrix rtt=\(rttLabel) delay=\(delayMs)ms scenario=\(scenario.label) n=\(seedCount) "
                        + "audible_audio_ms(min=\(sortedAudible.first ?? 0) p50=\(audibleP50) p95=\(audibleP95) max=\(audibleMax) breaks5s_p50=\(breaks5sP50) breaks5s_p95=\(breaks5sP95) breaks5s_max=\(breaks5sMax)) "
                        + "routed_packet_arrival_ms(min=\(sortedRouted.first ?? 0) p50=\(routedP50) p95=\(routedP95) max=\(routedMax)) "
                        + "sender_connected_ms(p50=\(Self.percentile(sortedConn, p: 0.50)) p95=\(Self.percentile(sortedConn, p: 0.95)) max=\(sortedConn.last ?? 0))"
                )
                if breaks5sMax, !sortedBreakdowns.isEmpty {
                    let minItem = sortedBreakdowns.first!
                    let p50Item = sortedBreakdowns[min(sortedBreakdowns.count - 1, Int((Double(sortedBreakdowns.count - 1) * 0.50).rounded()))]
                    let p95Item = sortedBreakdowns[min(sortedBreakdowns.count - 1, Int((Double(sortedBreakdowns.count - 1) * 0.95).rounded()))]
                    let maxItem = sortedBreakdowns.last!
                    func fmt(_ b: RecoveryBreakdown) -> String {
                        "total=\(b.audibleMs)(tunnel=\(b.tunnelDelayMs)+connect=\(b.connectMs)[wait=\(b.connectWaitMs)+tcp=\(b.tcpHandshakeMs)+hc=\(b.helloChallengeMs)]+handshake=\(b.handshakeMs)+playout=\(b.playoutMs),new=\(b.usedNewLink),connIdx=\(b.winningConnectIndex))"
                    }
                    print(
                        "[SIM-BREAKDOWN] rtt=\(rttLabel) delay=\(delayMs)ms scenario=\(scenario.label) "
                            + "min=\(fmt(minItem)) | p50=\(fmt(p50Item)) | p95=\(fmt(p95Item)) | max=\(fmt(maxItem))"
                    )
                }
                XCTAssertEqual(sortedAudible.count, Int(seedCount))
                XCTAssertEqual(sortedRouted.count, Int(seedCount))
            }
        }
    }

    // MARK: 1. 10-second silent blackout matrix at 250 ms RTT: tunnel return delay x (old link survives, new link needed)

    func testTenSecondSilentBlackout_TunnelDelayMatrix_100SeedsPerCell() {
        runBlackoutMatrix(rttLabel: "250ms", oneWayDelayMs: 125, jitterMs: 10, seedBaseOffset: 0)
    }

    // MARK: 1b. 10-second silent blackout matrix at 60 ms RTT: tunnel return delay x (old link survives, new link needed)

    func testTenSecondSilentBlackout_60msRTT_TunnelDelayMatrix_100SeedsPerCell() {
        runBlackoutMatrix(rttLabel: "60ms", oneWayDelayMs: 30, jitterMs: 10, seedBaseOffset: 100_000)
    }

    // MARK: 2. 30 simulated minutes (normal suite) or 6 simulated hours (12 x 30 min under MICLINK_LONG_EXPLORE=1)
    //          at 5% loss and 250 ms RTT with corrected dcSCTP timing & Mac silences > 1 s

    func testSimulation_SixHoursAt5PercentLossAnd250msRTT_NeedlessReconnects() {
        let seedCount: UInt64 = Self.isLongExploreEnabled ? 12 : 1
        let durationMs: UInt64 = 30 * 60 * 1_000 // 1,800,000 ms (30 min x 1 in normal suite; 30 min x 12 = 6 hours under MICLINK_LONG_EXPLORE=1)
        let metricLabel = Self.isLongExploreEnabled ? "6_sim_hours" : "30_sim_minutes"

        struct EnduranceOutcome {
            var failures: [String] = []
            var recoveries: Int = 0
            var attempts: Int = 0
            var stalls: Int = 0
            var controlDelayed: Int = 0
            var observedMs: UInt64 = 0
            var markerCount: UInt64 = 0
            var longestAudibleGapMs: UInt64 = 0
            var audibleSilencesOver1sMs: [UInt64] = []
            var routedSilencesOver1sMs: [UInt64] = []
            var routeDetachDurationsMs: [UInt64] = []
        }

        final class EnduranceBucket: @unchecked Sendable {
            var outcome = EnduranceOutcome()
        }

        let totalSeeds = Int(seedCount)
        let buckets = (0..<totalSeeds).map { _ in EnduranceBucket() }

        DispatchQueue.concurrentPerform(iterations: totalSeeds) { idx in
            let seed = UInt64(idx + 1)
            var out = EnduranceOutcome()

            var config = NetworkConfig()
            config.oneWayDelayMs = 125 // 250 ms RTT
            config.jitterMs = 10
            config.lossRate = 0.05
            config.recordPacketTimelines = false

            let sim = TwoMachineSimulator(seed: 1_000 + seed, config: config)
            sim.bootBoth()
            sim.run(until: durationMs)

            if let err = sim.healthyConnectedFailure() {
                out.failures.append("Seed \(seed): \(err)")
            }
            if sim.maxObservedPendingConnections > Timing.maxPendingConnectionsPerSource {
                out.failures.append("Seed \(seed): maxObservedPendingConnections \(sim.maxObservedPendingConnections) > \(Timing.maxPendingConnectionsPerSource)")
            }

            // Require audible markers in every run and measure from the established
            // stream window start through durationMs, including leading and trailing silence.
            let audibleSummary = sim.audibleSilenceSummary(through: durationMs)
            let routedSummary = sim.routedSilenceSummary(through: durationMs)
            if audibleSummary.markerCount == 0 {
                out.failures.append("Seed \(seed): expected audible markers in 30-min run")
            }
            if audibleSummary.observedMs <= durationMs - 10_000 {
                out.failures.append("Seed \(seed): observation window too short (\(audibleSummary.observedMs) ms)")
            }
            if !audibleSummary.silencesOverThresholdMs.isEmpty {
                out.failures.append("Seed \(seed): unexpected Mac audible silences > 1 s: \(audibleSummary.silencesOverThresholdMs)")
            }
            if audibleSummary.longestGapMs > 1_000 {
                out.failures.append("Seed \(seed): longest audible gap exceeded 1000 ms bound (\(audibleSummary.longestGapMs) ms)")
            }

            out.recoveries = sim.needlessRecoveryEntries
            out.attempts = sim.totalReconnectAttemptsAfterInitialConnect
            out.stalls = sim.receiverStallCount
            out.controlDelayed = sim.receiverControlDelayedCount
            out.observedMs = audibleSummary.observedMs
            out.markerCount = audibleSummary.markerCount
            out.longestAudibleGapMs = audibleSummary.longestGapMs
            out.audibleSilencesOver1sMs = audibleSummary.silencesOverThresholdMs
            out.routedSilencesOver1sMs = routedSummary.silencesOverThresholdMs
            out.routeDetachDurationsMs = sim.routeDetaches(through: durationMs)
            buckets[idx].outcome = out
        }

        var recoveryCounts: [Int] = []
        var attemptCounts: [Int] = []
        var receiverStallCounts: [Int] = []
        var receiverControlDelayedCounts: [Int] = []
        var allAudibleSilencesOver1sMs: [UInt64] = []
        var allRoutedSilencesOver1sMs: [UInt64] = []
        var allRouteDetachDurationsMs: [UInt64] = []
        var longestAudibleGapOverallMs: UInt64 = 0
        var totalObservedMs: UInt64 = 0
        var totalAudibleMarkers: UInt64 = 0

        for bucket in buckets {
            let out = bucket.outcome
            for msg in out.failures {
                XCTFail(msg)
            }
            recoveryCounts.append(out.recoveries)
            attemptCounts.append(out.attempts)
            receiverStallCounts.append(out.stalls)
            receiverControlDelayedCounts.append(out.controlDelayed)
            totalObservedMs += out.observedMs
            totalAudibleMarkers += out.markerCount
            longestAudibleGapOverallMs = max(longestAudibleGapOverallMs, out.longestAudibleGapMs)
            allAudibleSilencesOver1sMs.append(contentsOf: out.audibleSilencesOver1sMs)
            allRoutedSilencesOver1sMs.append(contentsOf: out.routedSilencesOver1sMs)
            allRouteDetachDurationsMs.append(contentsOf: out.routeDetachDurationsMs)
        }

        let totalRecoveries = recoveryCounts.reduce(0, +)
        let totalAttempts = attemptCounts.reduce(0, +)
        let totalStalls = receiverStallCounts.reduce(0, +)
        let totalControlDelayed = receiverControlDelayedCounts.reduce(0, +)
        let maxRecoveries = recoveryCounts.max() ?? 0
        let sortedAudibleSilences = allAudibleSilencesOver1sMs.sorted()
        let sortedRoutedSilences = allRoutedSilencesOver1sMs.sorted()
        let detachesOver1s = allRouteDetachDurationsMs.filter { $0 > 1_000 }.sorted()
        print(
            "[SIM-METRIC] \(metricLabel) @ 5% loss, 250ms RTT (dcSCTP RTO, n=\(seedCount)x30min, observed_ms=\(totalObservedMs), audible_markers=\(totalAudibleMarkers)): "
                + "total_needless_recoveries=\(totalRecoveries), max_per_30min=\(maxRecoveries), "
                + "total_reconnect_attempts=\(totalAttempts), total_receiver_stalls=\(totalStalls), "
                + "total_receiver_control_delayed=\(totalControlDelayed), "
                + "recoveries_per_seed=\(recoveryCounts), attempts_per_seed=\(attemptCounts)"
        )
        print(
            "[SIM-METRIC] \(metricLabel)_mac_silences @ 5% loss, 250ms RTT (observed_ms=\(totalObservedMs), audible_markers=\(totalAudibleMarkers)): "
                + "audible_silences_over_1s(count=\(sortedAudibleSilences.count) min=\(sortedAudibleSilences.first ?? 0) p50=\(Self.percentile(sortedAudibleSilences, p: 0.50)) p95=\(Self.percentile(sortedAudibleSilences, p: 0.95)) max=\(sortedAudibleSilences.last ?? 0) values=\(sortedAudibleSilences)) "
                + "longest_audible_gap_ms=\(longestAudibleGapOverallMs) "
                + "routed_silences_over_1s(count=\(sortedRoutedSilences.count) max=\(sortedRoutedSilences.last ?? 0)) "
                + "route_detaches(total=\(allRouteDetachDurationsMs.count) over_1s=\(detachesOver1s.count) max=\(allRouteDetachDurationsMs.max() ?? 0))"
        )
        XCTAssertEqual(recoveryCounts.count, Int(seedCount))
        XCTAssertEqual(sortedAudibleSilences.count, 0)
        XCTAssertLessThanOrEqual(longestAudibleGapOverallMs, 1_000)
        XCTAssertGreaterThan(totalAudibleMarkers, 0)
    }

    // MARK: 3. Lost Answer (both silent wire drop and TCP write failure) across 40 seeds

    func testSimulation_LostAnswer_BothModes_40Seeds() {
        var combinedConnectTimes: [UInt64] = []
        var silentConnectTimes: [UInt64] = []
        var writeFailConnectTimes: [UInt64] = []
        var combinedAudibleTimes: [UInt64] = []
        var combinedRoutedTimes: [UInt64] = []
        var lostAnswerBreakdowns: [(audibleMs: UInt64, openStarted: UInt64, openedAt: UInt64, routedAt: UInt64, playoutMs: UInt64, connIdx: Int, seed: UInt64)] = []

        for seed: UInt64 in 1...40 {
            var config = NetworkConfig()
            config.oneWayDelayMs = 60
            config.jitterMs = 10
            config.lossRate = 0.02
            config.dropNextAnswers = 1
            let mode: AnswerDropMode = (seed % 2 == 0) ? .silentWireDrop : .tcpWriteFailure
            config.answerDropMode = mode

            let sim = TwoMachineSimulator(seed: 2_000 + seed, config: config)
            sim.bootBoth()
            sim.run(until: 20_000)

            sim.assertHealthyConnected()
            if let connMs = sim.initialConnectedAtMs {
                combinedConnectTimes.append(connMs)
                if mode == .silentWireDrop {
                    silentConnectTimes.append(connMs)
                } else {
                    writeFailConnectTimes.append(connMs)
                }
            }
            if let firstAudible = sim.audibleMarkerExits.first,
               let matchedRouted = sim.routedPacketArrivals.first(where: {
                   $0.linkID == firstAudible.linkID
                       && $0.routeGeneration == firstAudible.routeGeneration
                       && $0.markerID == firstAudible.markerID
               })
            {
                combinedAudibleTimes.append(firstAudible.audibleMs)
                combinedRoutedTimes.append(matchedRouted.arrivalMs)
                if let st = sim.linkStats(forReceiverLinkID: matchedRouted.linkID), let openedAt = st.openedAtMs {
                    lostAnswerBreakdowns.append((
                        audibleMs: firstAudible.audibleMs,
                        openStarted: st.openStartedAtMs,
                        openedAt: openedAt,
                        routedAt: matchedRouted.arrivalMs,
                        playoutMs: firstAudible.audibleMs - matchedRouted.arrivalMs,
                        connIdx: st.winningConnectIndex ?? -1,
                        seed: seed
                    ))
                }
            }
        }

        let sortedAll = combinedConnectTimes.sorted()
        let sortedSilent = silentConnectTimes.sorted()
        let sortedWriteFail = writeFailConnectTimes.sorted()
        let sortedAudible = combinedAudibleTimes.sorted()
        let sortedRouted = combinedRoutedTimes.sorted()
        print(
            "[SIM-METRIC] Lost Answer (n=40, 120ms RTT, 2% loss) sender_connected_ms: "
                + "all(min=\(sortedAll.first ?? 0) p50=\(Self.percentile(sortedAll, p: 0.50)) p95=\(Self.percentile(sortedAll, p: 0.95)) max=\(sortedAll.last ?? 0)) "
                + "silentWireDrop(n=20, min=\(sortedSilent.first ?? 0) p50=\(Self.percentile(sortedSilent, p: 0.50)) p95=\(Self.percentile(sortedSilent, p: 0.95)) max=\(sortedSilent.last ?? 0)) "
                + "tcpWriteFailure(n=20, min=\(sortedWriteFail.first ?? 0) p50=\(Self.percentile(sortedWriteFail, p: 0.50)) p95=\(Self.percentile(sortedWriteFail, p: 0.95)) max=\(sortedWriteFail.last ?? 0))"
        )
        print(
            "[SIM-METRIC] Lost Answer (n=40) audible_audio_ms(min=\(sortedAudible.first ?? 0) p50=\(Self.percentile(sortedAudible, p: 0.50)) p95=\(Self.percentile(sortedAudible, p: 0.95)) max=\(sortedAudible.last ?? 0)) "
                + "routed_packet_arrival_ms(min=\(sortedRouted.first ?? 0) p50=\(Self.percentile(sortedRouted, p: 0.50)) p95=\(Self.percentile(sortedRouted, p: 0.95)) max=\(sortedRouted.last ?? 0))"
        )
        let sortedLA = lostAnswerBreakdowns.sorted { $0.audibleMs < $1.audibleMs }
        if let maxLA = sortedLA.last, maxLA.audibleMs > 5_000 {
            let minLA = sortedLA.first!
            let p50LA = sortedLA[min(sortedLA.count - 1, Int((Double(sortedLA.count - 1) * 0.50).rounded()))]
            let p95LA = sortedLA[min(sortedLA.count - 1, Int((Double(sortedLA.count - 1) * 0.95).rounded()))]
            func fmtLA(_ x: (audibleMs: UInt64, openStarted: UInt64, openedAt: UInt64, routedAt: UInt64, playoutMs: UInt64, connIdx: Int, seed: UInt64)) -> String {
                "total=\(x.audibleMs)(priorAttemptAndRetry=\(x.openStarted)+connect=\(x.openedAt - x.openStarted)+handshake=\(x.routedAt - x.openedAt)+playout=\(x.playoutMs),connIdx=\(x.connIdx))"
            }
            print("[SIM-BREAKDOWN] Lost Answer min=\(fmtLA(minLA)) | p50=\(fmtLA(p50LA)) | p95=\(fmtLA(p95LA)) | max=\(fmtLA(maxLA))")
        }
        XCTAssertEqual(sortedAll.count, 40)
        XCTAssertEqual(sortedAudible.count, 40)
    }

    // MARK: 4. Mac sleep and wake across 30 seeds

    func testSimulation_MacSleepAndWake_30Seeds() {
        var wakeAudibleTimes: [UInt64] = []
        var wakeRoutedTimes: [UInt64] = []

        for seed: UInt64 in 1...30 {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 10
            config.lossRate = 0.01

            let sim = TwoMachineSimulator(seed: 3_000 + seed, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()

            // Mac sleeps at t=5000 for 4..8 seconds.
            let sleepDuration: UInt64 = 4_000 + (seed % 5) * 1_000
            let wakeAt = 5_000 + sleepDuration
            sim.stepReceiver(.sleep)
            XCTAssertTrue(sim.receiver.state.asleep)
            XCTAssertNil(sim.receiver.routedLinkID)
            XCTAssertEqual(sim.receiver.state.output, .stopped)

            sim.run(until: wakeAt)
            // Still asleep -> zero routes!
            XCTAssertNil(sim.receiver.routedLinkID)
            sim.markHealPoint(at: wakeAt)
            let preWakeRoutedCount = sim.routedPacketArrivals.count
            let preWakeAudibleCount = sim.audibleMarkerExits.count

            sim.stepReceiver(.wake)
            sim.run(until: wakeAt + 12_000)

            sim.assertHealthyConnected()
            if let activeID = sim.receiver.routedLinkID {
                XCTAssertGreaterThanOrEqual(
                    sim.postHealAudibleMarkerCount(linkID: activeID, routeGeneration: sim.currentRouteGeneration),
                    6,
                    "Seed \(seed): expected fresh post-wake audible markers on active route generation"
                )
            }
            let postWakeRouted = sim.routedPacketArrivals.dropFirst(preWakeRoutedCount)
                .filter { $0.arrivalMs >= wakeAt && $0.createdAtMs > wakeAt }
            let postWakeAudible = sim.audibleMarkerExits.dropFirst(preWakeAudibleCount)
                .filter { $0.audibleMs >= wakeAt && $0.createdAtMs > wakeAt }
            if let firstAudible = postWakeAudible.first,
               let matchedRouted = postWakeRouted.first(where: {
                   $0.linkID == firstAudible.linkID
                       && $0.routeGeneration == firstAudible.routeGeneration
                       && $0.markerID == firstAudible.markerID
               })
            {
                wakeRoutedTimes.append(matchedRouted.arrivalMs - wakeAt)
                wakeAudibleTimes.append(firstAudible.audibleMs - wakeAt)
            } else {
                XCTFail("Seed \(seed): no post-wake routed/audible audio after Mac wake")
            }
        }

        let sortedAudible = wakeAudibleTimes.sorted()
        let sortedRouted = wakeRoutedTimes.sorted()
        print(
            "[SIM-METRIC] Mac sleep/wake (n=30) audible_audio_ms: min=\(sortedAudible.first ?? 0) p50=\(Self.percentile(sortedAudible, p: 0.50)) p95=\(Self.percentile(sortedAudible, p: 0.95)) max=\(sortedAudible.last ?? 0) "
                + "| routed_packet_arrival_ms: min=\(sortedRouted.first ?? 0) p50=\(Self.percentile(sortedRouted, p: 0.50)) p95=\(Self.percentile(sortedRouted, p: 0.95)) max=\(sortedRouted.last ?? 0)"
        )
        XCTAssertEqual(sortedAudible.count, 30)
    }

    // MARK: 5. iPad pause and resume across 30 seeds (including needsForeground)

    func testSimulation_IPadPauseAndResume_30Seeds() {
        for seed: UInt64 in 1...30 {
            var config = NetworkConfig()
            config.oneWayDelayMs = 50
            config.jitterMs = 10
            config.lossRate = 0.02

            let sim = TwoMachineSimulator(seed: 4_000 + seed, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()

            let sessionBeforePause = sim.sender.state.active!.session
            let epoch = sim.sender.state.epoch

            // Pause iPad for 8 seconds (well past 1.5s / 3s audio deadlines — must stay alive on reports alone!).
            let pauseState: CaptureEvent = (seed % 3 == 0)
                ? .needsForeground
                : (seed % 3 == 1 ? .interrupted : .microphoneCoveredOrMuted)

            if pauseState == .needsForeground {
                sim.stepSender(.foreground(false))
            }
            sim.stepSender(.capture(epoch, pauseState))
            sim.run(until: 13_000)

            // During pause: route must be silent, link must survive without unnecessary reconnect!
            sim.assertSafetyInvariants()
            XCTAssertNil(sim.receiver.routedLinkID, "Seed \(seed): playout must be silent during pause")
            XCTAssertEqual(sim.receiver.state.active?.phase, .paused, "Seed \(seed): receiver should be paused")
            XCTAssertTrue(sim.sender.isConnected, "Seed \(seed): sender should remain connected during pause")
            XCTAssertEqual(sim.sender.state.active?.session, sessionBeforePause, "Seed \(seed): link should survive pause")

            // Resume!
            sim.markHealPoint(at: 13_000)
            if pauseState == .needsForeground {
                sim.stepSender(.foreground(true)) // triggers retryCapture -> simulator delivers .running
            } else {
                sim.stepSender(.capture(epoch, .running))
            }
            sim.run(until: 18_000)
            sim.assertHealthyConnected()
            XCTAssertEqual(sim.sender.state.active?.session, sessionBeforePause)
            XCTAssertGreaterThanOrEqual(
                sim.postHealAudibleMarkerCount(linkID: sim.receiver.routedLinkID!, routeGeneration: sim.currentRouteGeneration),
                6,
                "Seed \(seed): expected fresh post-resume audible markers on active route generation"
            )
        }
    }

    // MARK: 6. Mute through a reconnect across 30 seeds

    func testSimulation_MuteThroughReconnect_30Seeds() {
        for seed: UInt64 in 1...30 {
            var config = NetworkConfig()
            config.oneWayDelayMs = 60
            config.jitterMs = 10
            config.lossRate = 0.02
            config.blackouts = [BlackoutWindow(startMs: 8_000, networkReturnMs: 18_000, tunnelReturnDelayMs: 0)]

            let sim = TwoMachineSimulator(seed: 5_000 + seed, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()

            // Mute before blackout.
            sim.stepSender(.mute(true))
            sim.run(until: 6_500)
            XCTAssertTrue(sim.sender.state.muted)
            XCTAssertFalse(sim.sender.isSending)
            XCTAssertEqual(sim.receiver.state.active?.muted, true)

            // Ride through the 10-second blackout and reconnect!
            sim.scheduleCustom(at: 18_000) {
                sim.markHealPoint(at: 18_000)
            }
            sim.run(until: 30_000)
            sim.assertHealthyConnected()
            XCTAssertGreaterThanOrEqual(
                sim.postHealAudibleMarkerCount(linkID: sim.receiver.routedLinkID!, routeGeneration: sim.currentRouteGeneration),
                6,
                "Seed \(seed): expected fresh post-blackout audible markers on active route generation"
            )
            XCTAssertTrue(sim.sender.state.muted, "Seed \(seed): mute must survive reconnect!")
            XCTAssertFalse(sim.sender.isSending, "Seed \(seed): sending indicator must stay false while muted")
            XCTAssertEqual(sim.receiver.state.active?.muted, true, "Seed \(seed): receiver must observe muted=true after reconnect")

            // Unmute after reconnect -> sending becomes true!
            sim.stepSender(.mute(false))
            sim.run(until: 32_000)
            sim.assertHealthyConnected()
            XCTAssertFalse(sim.sender.state.muted)
            XCTAssertTrue(sim.sender.isSending)
            XCTAssertEqual(sim.receiver.state.active?.muted, false)
        }
    }

    // MARK: 7. Credential removed mid-negotiation across 30 seeds

    func testSimulation_CredentialRemovedMidNegotiation_30Seeds() {
        for seed: UInt64 in 1...30 {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 5
            config.lossRate = 0.0

            let sim = TwoMachineSimulator(seed: 6_000 + seed, config: config)
            sim.bootBoth()

            // Remove credential mid-negotiation at varied offsets (50..300 ms into negotiation),
            // alternating between Receiver-side revocation and Sender-side removal.
            let revokeAt: UInt64 = 50 + (seed % 10) * 25
            let revokeOnReceiver = (seed % 2 == 0)
            sim.scheduleCustom(at: revokeAt) {
                if revokeOnReceiver {
                    sim.stepReceiver(.credential(active: nil))
                } else {
                    sim.stepSender(.credential(active: nil))
                }
            }

            // Run long enough for Receiver output stop (5 s) and Sender refusal halt (≥15 s + retries).
            sim.run(until: 35_000)

            sim.assertSafetyInvariants()
            XCTAssertNil(sim.receiver.routedLinkID, "Seed \(seed): revoked link must not be routed")
            XCTAssertNil(sim.receiver.state.active, "Seed \(seed): receiver must have no active link")
            XCTAssertNil(sim.receiver.state.staged, "Seed \(seed): receiver must have no staged link")
            XCTAssertEqual(sim.receiver.state.output, .stopped, "Seed \(seed): receiver output must stop after grace period")

            XCTAssertFalse(sim.sender.state.wanted, "Seed \(seed): sender must have halted")
            XCTAssertNil(sim.sender.state.active)
            XCTAssertNil(sim.sender.state.staged)
            XCTAssertTrue(sim.sender.state.alarms.isEmpty, "Seed \(seed): sender must leak zero alarms on halt")

            if revokeOnReceiver {
                if sim.deliveredAuthenticatedRevokedByeCount > 0 {
                    XCTAssertEqual(
                        sim.sender.state.message,
                        "Mac revoked pairing — pair again or tap Start to retry",
                        "Seed \(seed): authenticated bye(\"revoked\") was delivered -> must halt with revocation message"
                    )
                    XCTAssertEqual(sim.sender.terminalReason, .revokedByMac)
                    XCTAssertEqual(sim.senderInvariantChecker.lastHaltCause, "revoked bye")
                } else {
                    XCTAssertEqual(
                        sim.sender.state.message,
                        "Pair again or tap Start to retry",
                        "Seed \(seed): bye(\"revoked\") was NOT delivered -> must halt via 15 s refusal threshold"
                    )
                    XCTAssertEqual(sim.sender.terminalReason, .repeatedlyRefused)
                    XCTAssertEqual(sim.senderInvariantChecker.lastHaltCause, "repeated notRecognised refusals")
                    XCTAssertGreaterThanOrEqual(
                        sim.senderHaltedAtMs ?? 0,
                        revokeAt + Timing.senderRefusalHaltSpanMs,
                        "Seed \(seed): without delivered bye(\"revoked\"), halt must satisfy the 15 s refusal span"
                    )
                }
                XCTAssertEqual(sim.sender.state.revision, TestFixtures.revision1, "Sender must never erase key on revocation or plain refusals!")
            } else {
                XCTAssertEqual(sim.sender.terminalReason, .credentialRemoved)
                XCTAssertNil(sim.sender.state.revision)
            }
        }
    }

    // MARK: 8. Combined Chaos Stress across 40 seeds

    func testSimulation_CombinedChaosStress_40Seeds() {
        for seed: UInt64 in 1...40 {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40 + (seed % 4) * 25 // 40..115 ms one-way
            config.jitterMs = 15
            config.lossRate = 0.03
            config.dropNextAnswers = Int(seed % 3) // 0, 1, or 2 dropped answers!
            config.answerDropMode = (seed % 2 == 0) ? .silentWireDrop : .tcpWriteFailure
            config.blackouts = [
                BlackoutWindow(startMs: 12_000, networkReturnMs: 18_000, tunnelReturnDelayMs: 0),
                BlackoutWindow(startMs: 30_000, networkReturnMs: 40_000, tunnelReturnDelayMs: 0),
            ]

            let sim = TwoMachineSimulator(seed: 7_000 + seed, config: config)
            sim.bootBoth()

            // Schedule a pause, mute toggle, and brief Mac sleep during the run.
            sim.scheduleCustom(at: 8_000) {
                sim.stepSender(.mute(true))
            }
            sim.scheduleCustom(at: 23_000) {
                let ep = sim.sender.state.epoch
                sim.stepSender(.capture(ep, .interrupted))
            }
            sim.scheduleCustom(at: 26_000) {
                let ep = sim.sender.state.epoch
                sim.stepSender(.capture(ep, .running))
            }
            sim.scheduleCustom(at: 45_000) {
                sim.stepReceiver(.sleep)
            }
            sim.scheduleCustom(at: 49_000) {
                sim.markHealPoint(at: 49_000)
                sim.stepReceiver(.wake)
            }
            sim.scheduleCustom(at: 52_000) {
                sim.stepSender(.mute(false))
            }

            // Network stays healthy from 49_000..65_000 -> must end cleanly connected!
            sim.run(until: 65_000)
            sim.assertHealthyConnected()
            XCTAssertTrue(sim.sender.isSending)
            XCTAssertGreaterThanOrEqual(
                sim.postHealAudibleMarkerCount(linkID: sim.receiver.routedLinkID!, routeGeneration: sim.currentRouteGeneration),
                6,
                "Seed \(seed): expected fresh post-chaos audible markers on active route generation"
            )
        }
    }

    // MARK: 9. Separate Handshake Legs with Loss & Retransmission

    func testSeparateHandshakeLegsOrderingTimingAndPerLegRetransmission() {
        // 1. Clean 100 ms RTT (50 ms one-way, 0 jitter) must execute all 14 directed handshake legs
        //    in strict protocol order and take at least 7 full RTTs (700 ms) before pair verification completes.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 50
            config.jitterMs = 0
            config.lossRate = 0.0

            let sim = TwoMachineSimulator(seed: 8_001, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()

            let expectedOrder: [HandshakeLeg] = [
                .tcpSyn, .tcpSynAck,
                .hello, .challenge,
                .offer, .answer,
                .iceRequest, .iceResponse,
                .dtlsFlight1, .dtlsFlight2,
                .dtlsFlight3, .dtlsFlight4,
                .pairVerifyRequest, .pairVerifyResponse,
            ]
            let actualLegs = sim.handshakeLegCompletions.map(\.leg)
            XCTAssertEqual(actualLegs, expectedOrder)

            let firstSynAt = sim.handshakeLegCompletions.first!.timeMs
            let lastPairVerifyAt = sim.handshakeLegCompletions.last!.timeMs
            // 13 one-way network legs between tcpSyn arrival and pairVerifyResponse arrival = 650 ms,
            // plus local create/gather/apply/crypto delays (> 700 ms from SYN send).
            XCTAssertGreaterThanOrEqual(lastPairVerifyAt - firstSynAt, 13 * config.oneWayDelayMs)
            XCTAssertGreaterThanOrEqual(sim.initialConnectedAtMs ?? 0, 8 * (2 * config.oneWayDelayMs))
        }

        // 2. Deterministic single-packet drop on each individual handshake leg triggers that leg's
        //    retransmission timer and still connects cleanly with zero safety violations.
        let legsToDrop: [(drop: HandshakeLeg, retransmitKey: HandshakeLeg)] = [
            (.tcpSyn, .tcpSyn),
            (.tcpSynAck, .tcpSyn),
            (.hello, .hello),
            (.challenge, .challenge),
            (.offer, .offer),
            (.answer, .answer),
            (.iceRequest, .iceRequest),
            (.iceResponse, .iceRequest),
            (.dtlsFlight1, .dtlsFlight1),
            (.dtlsFlight2, .dtlsFlight1),
            (.dtlsFlight3, .dtlsFlight3),
            (.dtlsFlight4, .dtlsFlight3),
            (.pairVerifyRequest, .pairVerifyRequest),
            (.pairVerifyResponse, .pairVerifyRequest),
        ]
        for (idx, item) in legsToDrop.enumerated() {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0
            config.maxParallelConnects = 1 // Isolate single-connection RFC RTO behavior per leg.
            config.dropNextLegPackets = [item.drop: 1]

            let sim = TwoMachineSimulator(seed: 8_100 + UInt64(idx), config: config)
            sim.bootBoth()
            sim.run(until: 8_000)
            sim.assertHealthyConnected()
            XCTAssertGreaterThanOrEqual(
                sim.handshakeLegRetransmissions[item.retransmitKey] ?? 0,
                1,
                "Expected retransmission on \(item.retransmitKey) when dropping \(item.drop)"
            )
        }
    }

    // MARK: 10. Playout Stage (Jitter Buffer, Decode, Output Pull) & Routed Arrival Separation

    func testPlayoutStageAddsJitterBufferDecodeAndOutputPullAndFlushesOnRouteDetach() {
        var config = NetworkConfig()
        config.oneWayDelayMs = 40
        config.jitterMs = 10
        config.lossRate = 0.0

        let sim = TwoMachineSimulator(seed: 10_001, config: config)
        sim.bootBoth()
        sim.run(until: 4_000)
        sim.assertHealthyConnected()

        guard let firstRouted = sim.routedPacketArrivals.first,
              let firstAudible = sim.audibleMarkerExits.first(where: {
                  $0.linkID == firstRouted.linkID
                      && $0.routeGeneration == firstRouted.routeGeneration
                      && $0.markerID == firstRouted.markerID
              })
        else {
            return XCTFail("Expected both routed-packet arrival and audible playout exit for first marker")
        }

        // First routed marker delay through playout:
        // jitter buffer (20 base + 2*10 jitter + 20 initial prime = 60 ms)
        // + Opus decode (2 ms) + 10 ms output pull wait (0..9 ms) + device buffer (14 ms) = 76..85 ms.
        let playoutLag = firstAudible.audibleMs - firstRouted.arrivalMs
        XCTAssertGreaterThanOrEqual(playoutLag, 76)
        XCTAssertLessThanOrEqual(playoutLag, 85)

        // Priming applies to the stream timeline and advances by frame duration (20 ms),
        // keeping every marker in strictly increasing markerID and audible timestamp order!
        let exits = sim.audibleMarkerExits
        XCTAssertGreaterThan(exits.count, 15)
        for i in 1..<exits.count where exits[i].linkID == exits[i - 1].linkID && exits[i].routeGeneration == exits[i - 1].routeGeneration {
            XCTAssertGreaterThan(exits[i].markerID, exits[i - 1].markerID)
            XCTAssertGreaterThanOrEqual(exits[i].audibleMs, exits[i - 1].audibleMs)
        }
        let steadyRouted = sim.routedPacketArrivals[10]
        let steadyAudible = sim.audibleMarkerExits.first {
            $0.linkID == steadyRouted.linkID
                && $0.routeGeneration == steadyRouted.routeGeneration
                && $0.markerID == steadyRouted.markerID
        }!
        let expectedSteadyAudibleMs = firstAudible.audibleMs + (steadyRouted.createdAtMs - firstRouted.createdAtMs)
        XCTAssertEqual(steadyAudible.audibleMs, expectedSteadyAudibleMs)
        let steadyLag = steadyAudible.audibleMs - steadyRouted.arrivalMs
        XCTAssertGreaterThanOrEqual(steadyLag, 66)
        XCTAssertLessThanOrEqual(steadyLag, 95)

        // Pause detaches route immediately -> markers still buffered in playout must be flushed and never become audible!
        let lastMarkerBeforePause = sim.routedPacketArrivals.last!.markerID
        let epoch = sim.sender.state.epoch
        sim.stepSender(.capture(epoch, .interrupted))
        // Immediately after Mac sleeps, output stops and flushes any queued markers.
        let audibleCountAtSleep = sim.audibleMarkerExits.count
        sim.stepReceiver(.sleep)
        sim.run(until: 4_500)
        XCTAssertEqual(sim.audibleMarkerExits.count, audibleCountAtSleep, "Stopped output must flush buffered playout markers")
        XCTAssertGreaterThan(lastMarkerBeforePause, 0)
    }

    // MARK: 11. Deterministic Consecutive-Loss Delivery Gaps (>1500/<3000 suppressed; >3000 triggers)

    func testConsecutiveControlLossWatchdogMarginSuppressedUnder3sAndTriggersOver3s() {
        // Case A: Configurable fixed base RTO = 600 ms at 250 ms RTT, 2 consecutive losses of health msg #6:
        // Wait = 600 + 1200 = 1800 ms, plus 500 ms interval = 2300 ms delivery gap (> 1500 ms and < 3000 ms).
        // Head-of-line blocks msg #7, #8, #9 until #6 arrives; the 3000 ms watchdog suppresses recovery!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 125
            config.jitterMs = 0
            config.lossRate = 0.0
            config.ctl.fixedBaseRtoMs = 600
            config.dropCtlTransmissions = [CtlDropKey(senderToReceiver: false, messageIndex: 6): 2]

            let sim = TwoMachineSimulator(seed: 11_001, config: config)
            sim.bootBoth()
            sim.run(until: 12_000)
            sim.assertHealthyConnected()

            let deliveries = sim.senderHealthDeliveryLog
            guard let idx5 = deliveries.firstIndex(where: { $0.messageIndex == 5 }),
                  let idx6 = deliveries.firstIndex(where: { $0.messageIndex == 6 }),
                  let idx7 = deliveries.firstIndex(where: { $0.messageIndex == 7 })
            else {
                return XCTFail("Expected health deliveries 5, 6, 7")
            }

            let gapMs = deliveries[idx6].timeMs - deliveries[idx5].timeMs
            XCTAssertGreaterThan(gapMs, 1_500, "Consecutive losses must produce delivery gap > 1500 ms (got \(gapMs) ms)")
            XCTAssertLessThan(gapMs, 3_000, "Delivery gap must remain below 3000 ms (got \(gapMs) ms)")
            // Head-of-line blocking: message #7 arrived earlier on wire and was delivered right with #6!
            XCTAssertEqual(deliveries[idx7].timeMs, deliveries[idx6].timeMs)
            // Recovery MUST stay suppressed!
            XCTAssertEqual(sim.needlessRecoveryEntries, 0, "3000 ms watchdog must suppress recovery for \(gapMs) ms gap")
            XCTAssertEqual(sim.totalReconnectAttemptsAfterInitialConnect, 0)
            print("[SIM-METRIC] deterministic 2-loss (baseRTO=600ms) health_gap_ms=\(gapMs) needless_recoveries=\(sim.needlessRecoveryEntries)")
        }

        // Case B: Default dynamic dcSCTP RTO (srtt + minRttVariance=220ms with 200ms delayed SACK) at 250 ms RTT,
        // 2 consecutive losses of health msg #8 -> also produces > 1500 ms and < 3000 ms gap with zero recovery!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 125
            config.jitterMs = 0
            config.lossRate = 0.0
            config.dropCtlTransmissions = [CtlDropKey(senderToReceiver: false, messageIndex: 8): 2]

            let sim = TwoMachineSimulator(seed: 11_002, config: config)
            sim.bootBoth()
            sim.run(until: 14_000)
            sim.assertHealthyConnected()

            let deliveries = sim.senderHealthDeliveryLog
            guard let idx7 = deliveries.firstIndex(where: { $0.messageIndex == 7 }),
                  let idx8 = deliveries.firstIndex(where: { $0.messageIndex == 8 })
            else {
                return XCTFail("Expected health deliveries 7 and 8")
            }

            let gapMs = deliveries[idx8].timeMs - deliveries[idx7].timeMs
            XCTAssertGreaterThan(gapMs, 1_500, "Default dcSCTP 2-loss gap must exceed 1500 ms (got \(gapMs) ms)")
            XCTAssertLessThan(gapMs, 3_000, "Default dcSCTP 2-loss gap must stay below 3000 ms (got \(gapMs) ms)")
            XCTAssertEqual(sim.needlessRecoveryEntries, 0)
            XCTAssertEqual(sim.totalReconnectAttemptsAfterInitialConnect, 0)
            print("[SIM-METRIC] deterministic 2-loss (dynamic dcSCTP) health_gap_ms=\(gapMs) needless_recoveries=\(sim.needlessRecoveryEntries)")
        }

        // Case C: Delivery gap exceeding 3000 ms (configurable base RTO = 1000 ms, 2 consecutive losses -> 3500 ms gap)
        // MUST fire the 3000 ms watchdog and trigger recovery!
        // Measure the actual last qualifying health receipt, expiration event, and next delivery
        // on the original link, and assert the deadline expired >= 3000 ms without renewal and initiated recovery.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 125
            config.jitterMs = 0
            config.lossRate = 0.0
            config.ctl.fixedBaseRtoMs = 1_000
            config.ctl.enableFastRetransmit = false
            config.dropCtlTransmissions = [CtlDropKey(senderToReceiver: false, messageIndex: 6): 2]

            let sim = TwoMachineSimulator(seed: 11_003, config: config)
            sim.bootBoth()
            sim.run(until: 15_000)
            sim.assertHealthyConnected()

            guard let originalLinkID = sim.senderHealthDeliveryLog.first?.senderLinkID else {
                return XCTFail("Expected initial link health deliveries")
            }
            let originalDeliveries = sim.senderHealthDeliveryLog.filter { $0.senderLinkID == originalLinkID }
            guard let lastBeforeGap = originalDeliveries.first(where: { $0.messageIndex == 5 && $0.wasQualifyingRenewal }) else {
                return XCTFail("Expected qualifying health delivery #5 on original link")
            }
            guard let expiry = sim.senderWatchdogExpiries.first(where: { $0.linkID == originalLinkID && $0.initiatedRecovery }) else {
                return XCTFail("Expected a watchdog expiration on original link that initiated recovery")
            }
            XCTAssertEqual(expiry.kind, .report, "Recovery must be initiated by .report watchdog expiry")
            XCTAssertEqual(
                expiry.timeMs - lastBeforeGap.timeMs,
                Timing.senderReportDeadlineMs,
                "Watchdog .report must expire at exact 3000 ms without qualifying renewal"
            )
            let qualifyingInGap = originalDeliveries.filter {
                $0.wasQualifyingRenewal && $0.timeMs > lastBeforeGap.timeMs && $0.timeMs <= expiry.timeMs
            }
            XCTAssertTrue(qualifyingInGap.isEmpty, "No qualifying health renewal may occur during the gap before expiry")

            guard let nextOnOriginal = originalDeliveries.first(where: { $0.messageIndex == 6 }) else {
                return XCTFail("Expected delayed health msg #6 to arrive on original link after 3500 ms gap")
            }
            let actualGapMs = nextOnOriginal.timeMs - lastBeforeGap.timeMs
            XCTAssertEqual(actualGapMs, 3_500, "Actual delivery gap on original link must be exact 3500 ms (got \(actualGapMs) ms)")
            XCTAssertGreaterThan(nextOnOriginal.timeMs, expiry.timeMs, "Next delivery must arrive after watchdog expiry")
            print("[SIM-METRIC] deterministic gap>3000ms (baseRTO=1000ms, 2 losses) actual_gap_ms=\(actualGapMs) expiry_after_ms=\(expiry.timeMs - lastBeforeGap.timeMs) kind=\(expiry.kind) recoveries=\(sim.needlessRecoveryEntries)")
            XCTAssertGreaterThanOrEqual(sim.needlessRecoveryEntries, 1)
            XCTAssertGreaterThanOrEqual(sim.totalReconnectAttemptsAfterInitialConnect, 1)
        }

        // Case D: Consecutive losses under default dynamic dcSCTP (with RFC 4960 HTNA fast retransmit)
        // producing a delivery gap > 3000 ms (4 consecutive losses: original + T3#1 + FastRetx#1 + T3#2)
        // triggers recovery cleanly.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 125
            config.jitterMs = 0
            config.lossRate = 0.0
            config.dropCtlTransmissions = [CtlDropKey(senderToReceiver: false, messageIndex: 8): 4]

            let sim = TwoMachineSimulator(seed: 11_004, config: config)
            sim.bootBoth()
            sim.run(until: 16_000)
            sim.assertHealthyConnected()

            guard let originalLinkID = sim.senderHealthDeliveryLog.first?.senderLinkID else {
                return XCTFail("Expected initial link health deliveries")
            }
            let originalDeliveries = sim.senderHealthDeliveryLog.filter { $0.senderLinkID == originalLinkID }
            guard let lastBeforeGap = originalDeliveries.first(where: { $0.messageIndex == 7 && $0.wasQualifyingRenewal }) else {
                return XCTFail("Expected qualifying health delivery #7 on original link")
            }
            guard let expiry = sim.senderWatchdogExpiries.first(where: { $0.linkID == originalLinkID && $0.initiatedRecovery }) else {
                return XCTFail("Expected a watchdog expiration on original link that initiated recovery")
            }
            XCTAssertEqual(expiry.kind, .report, "Recovery must be initiated by .report watchdog expiry")
            XCTAssertEqual(
                expiry.timeMs - lastBeforeGap.timeMs,
                Timing.senderReportDeadlineMs,
                "Watchdog .report must expire at exact 3000 ms without qualifying renewal"
            )
            let qualifyingInGap = originalDeliveries.filter {
                $0.wasQualifyingRenewal && $0.timeMs > lastBeforeGap.timeMs && $0.timeMs <= expiry.timeMs
            }
            XCTAssertTrue(qualifyingInGap.isEmpty, "No qualifying health renewal may occur during the gap before expiry")

            guard let nextOnOriginal = originalDeliveries.first(where: { $0.messageIndex == 8 }) else {
                return XCTFail("Expected delayed health msg #8 to arrive on original link after 3750 ms gap")
            }
            let actualGapMs = nextOnOriginal.timeMs - lastBeforeGap.timeMs
            XCTAssertEqual(actualGapMs, 3_750, "Actual delivery gap on original link must be exact 3750 ms (got \(actualGapMs) ms)")
            XCTAssertGreaterThan(nextOnOriginal.timeMs, expiry.timeMs, "Next delivery must arrive after watchdog expiry")
            print("[SIM-METRIC] deterministic 4-loss (dynamic dcSCTP) actual_gap_ms=\(actualGapMs) expiry_after_ms=\(expiry.timeMs - lastBeforeGap.timeMs) kind=\(expiry.kind) recoveries=\(sim.needlessRecoveryEntries)")
            XCTAssertGreaterThanOrEqual(sim.needlessRecoveryEntries, 1)
            XCTAssertGreaterThanOrEqual(sim.totalReconnectAttemptsAfterInitialConnect, 1)
        }
    }

    // MARK: 12. Sliding-Window Staggered TCP Connects, Cutoff, Eviction & Refusal

    func testStaggeredParallelTCPConnectsAnd3000msOpenTimeout() {
        // 1. Clean fast path (100 ms RTT < 400 ms stagger): starts only 1 TCP connect, closes 0, evicts 0.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 50
            config.jitterMs = 0
            config.lossRate = 0.0

            let sim = TwoMachineSimulator(seed: 16_001, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.winningConnectIndex, 0)
            XCTAssertEqual(stats.tcpConnectsStarted, 1)
            XCTAssertEqual(stats.tcpConnectsClosedOnWin, 0)
            XCTAssertEqual(stats.tcpConnectsEvicted, 0)
            XCTAssertLessThanOrEqual(sim.maxObservedConcurrentClientConnects, Timing.senderMaxParallelConnects)
            XCTAssertLessThanOrEqual(sim.maxObservedPendingConnections, Timing.maxPendingConnectionsPerSource)
        }

        // 2. Single dropped SYN at 80 ms RTT: connect #1 starts at +400 ms and wins (~480 ms, before #0's 1000 ms SYN RTO),
        //    closes #0 immediately, never starts #2.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0
            config.dropNextLegPackets = [.tcpSyn: 1]

            let sim = TwoMachineSimulator(seed: 16_002, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.winningConnectIndex, 1)
            XCTAssertEqual(stats.tcpConnectsStarted, 2)
            XCTAssertEqual(stats.tcpConnectsClosedOnWin, 1)
            XCTAssertEqual(stats.tcpConnectsEvicted, 0)
            XCTAssertEqual(sim.handshakeLegRetransmissions[.tcpSyn] ?? 0, 0, "Staggered #1 should beat #0's 1000 ms SYN RTO")
            XCTAssertEqual(stats.tcpConnectedAtMs! - stats.firstSynSentAtMs!, 400 + 80)
        }

        // 3. Two dropped SYNs at 80 ms RTT: connect #2 starts at +800 ms and wins (~880 ms), closes #0 and #1 immediately.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0
            config.dropNextLegPackets = [.tcpSyn: 2]

            let sim = TwoMachineSimulator(seed: 16_003, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.winningConnectIndex, 2)
            XCTAssertEqual(stats.tcpConnectsStarted, 3)
            XCTAssertEqual(stats.tcpConnectsClosedOnWin, 2)
            XCTAssertEqual(stats.tcpConnectsEvicted, 0)
            XCTAssertEqual(stats.tcpConnectedAtMs! - stats.firstSynSentAtMs!, 800 + 80)
        }

        // 4. Three dropped SYNs at 250 ms RTT: at +1200 ms (before #0's 1000 ms retry SYN-ACK returns at +1250 ms),
        //    connect #3 starts, evicts oldest unfinished #0 first (keeping <= 3 open), and wins at +1450 ms!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 125
            config.jitterMs = 0
            config.lossRate = 0.0
            config.dropNextLegPackets = [.tcpSyn: 3]

            let sim = TwoMachineSimulator(seed: 16_004, config: config)
            sim.bootBoth()
            sim.run(until: 6_000)
            sim.assertHealthyConnected()
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.winningConnectIndex, 3)
            XCTAssertEqual(stats.tcpConnectsStarted, 4)
            XCTAssertEqual(stats.tcpConnectsEvicted, 1, "Starting #3 must close oldest unfinished #0 first")
            XCTAssertEqual(stats.tcpConnectsClosedOnWin, 2, "Winning #3 must close #1 and #2 at once")
            XCTAssertEqual(stats.tcpConnectStartOffsetsMs, [1, 401, 801, 1_201])
            XCTAssertEqual(sim.maxObservedConcurrentClientConnects, Timing.senderMaxParallelConnects)
            XCTAssertLessThanOrEqual(sim.maxObservedPendingConnections, Timing.maxPendingConnectionsPerSource)
            // Single attempt succeeded within 3000 ms open timeout (no wasted retry!).
            XCTAssertEqual(sim.totalTcpConnectsStarted, 4)
        }

        // 5. Late tunnel return (2000 ms blackout at 250 ms RTT): continuous 400 ms stagger with eviction
        //    fires a fresh SYN at +2000 ms (connect #5) instead of waiting out a 1700 ms SYN dead zone!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 125
            config.jitterMs = 0
            config.lossRate = 0.0
            config.blackouts = [BlackoutWindow(startMs: 0, networkReturnMs: 2_000, tunnelReturnDelayMs: 0)]

            let sim = TwoMachineSimulator(seed: 16_005, config: config)
            sim.bootBoth()
            sim.run(until: 8_000)
            sim.assertHealthyConnected()
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.winningConnectIndex, 5, "Connect #5 at +2001 ms should catch the tunnel return immediately")
            XCTAssertEqual(stats.tcpConnectsStarted, 6)
            XCTAssertEqual(stats.tcpConnectsEvicted, 3, "Connects #0, #1, #2 must be evicted as #3, #4, #5 start")
            XCTAssertEqual(stats.tcpConnectsClosedOnWin, 2)
            XCTAssertEqual(sim.maxObservedConcurrentClientConnects, Timing.senderMaxParallelConnects)
            // Connected on the VERY FIRST open attempt (total connects == 6, zero open timeout!).
            XCTAssertEqual(sim.totalTcpConnectsStarted, 6)
        }

        // 6. Full 3000 ms open blackout: no connect starts in the last 400 ms of the 3000 ms open step.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 50
            config.jitterMs = 0
            config.lossRate = 0.0
            config.blackouts = [BlackoutWindow(startMs: 0, networkReturnMs: 3_500, tunnelReturnDelayMs: 0)]

            let sim = TwoMachineSimulator(seed: 16_006, config: config)
            sim.bootBoth()
            sim.run(until: 100)
            guard let firstAttemptID = sim.sender.state.staged?.id else {
                return XCTFail("Expected staged link in opening phase")
            }
            sim.run(until: 8_000)
            sim.assertHealthyConnected()

            guard let firstStats = sim.senderLinkOpenStats(forSenderLinkID: firstAttemptID) else {
                return XCTFail("Expected open stats for timed-out first attempt")
            }
            XCTAssertEqual(
                firstStats.tcpConnectStartOffsetsMs,
                [1, 401, 801, 1_201, 1_601, 2_001, 2_401],
                "Connects must fire every 400 ms and stop before the last 400 ms of the 3000 ms open window"
            )
            for offset in firstStats.tcpConnectStartOffsetsMs {
                XCTAssertLessThan(
                    offset,
                    Timing.senderOpenTimeoutMs - Timing.senderConnectStaggerMs,
                    "No connect may start in the last 400 ms of the 3000 ms open step"
                )
            }
            XCTAssertEqual(firstStats.tcpConnectsEvicted, 4)
            XCTAssertEqual(sim.maxObservedConcurrentClientConnects, Timing.senderMaxParallelConnects)
            XCTAssertTrue(sim.openRefusalReports.isEmpty, "Silent blackout drops must not report TCP refusal")
        }

        // 7. Refusal rule (fast RTT 80 ms): 3 connects started (#0, #1, #2), all 3 refused with none open ->
        //    reports refusal immediately once all 3 started connects were refused (~881 ms).
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0
            config.refuseAllTcpConnects = true

            let sim = TwoMachineSimulator(seed: 16_007, config: config)
            sim.bootBoth()
            sim.run(until: 1_500)
            sim.assertSafetyInvariants()

            XCTAssertGreaterThanOrEqual(sim.openRefusalReports.count, 1)
            let firstReport = sim.openRefusalReports[0]
            XCTAssertEqual(firstReport.refusedCount, 3)
            // Connect #0 (1->81), #1 (401->481), #2 (801->881): reported well before 3000 ms open timeout!
            XCTAssertLessThan(firstReport.timeMs, 1_000)
            XCTAssertEqual(sim.senderLinkOpenStats(forSenderLinkID: firstReport.senderLinkID)?.tcpConnectsStarted, 3)
        }

        // 8. Refusal rule (slow RTT 500 ms > 400 ms stagger, all refused): connects #0, #1, #2 all refused
        //    by ~1301 ms while #3 is still open -> MUST wait for open connects; refusal is reported only once
        //    every started connect (#0..#6 before the final 400 ms cutoff) has been refused (~2901 ms).
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 250
            config.jitterMs = 0
            config.lossRate = 0.0
            config.refuseAllTcpConnects = true

            let sim = TwoMachineSimulator(seed: 16_008, config: config)
            sim.bootBoth()
            sim.run(until: 100)
            guard let firstAttemptID = sim.sender.state.staged?.id else {
                return XCTFail("Expected first attempt in .opening")
            }
            let openStartMs = sim.senderLinkOpenStats(forSenderLinkID: firstAttemptID)!.openStartedAtMs

            // At +1500 ms, #0..#2 were refused, but #3 is still open -> MUST NOT have reported refusal yet!
            sim.run(until: openStartMs + 1_500)
            XCTAssertTrue(
                sim.openRefusalReports.isEmpty,
                "Must wait for still-open connect #3 instead of reporting refusal after 3 refusals"
            )
            XCTAssertEqual(sim.sender.state.staged?.id, firstAttemptID)

            // Once all 7 started connects (#0..#6, stopping before final 400 ms) are refused at +2901 ms
            // with none remaining open, refusal IS reported before the 3000 ms open timeout!
            sim.run(until: openStartMs + 3_050)
            sim.assertSafetyInvariants()

            XCTAssertEqual(sim.openRefusalReports.count, 1)
            let report = sim.openRefusalReports[0]
            XCTAssertEqual(report.senderLinkID, firstAttemptID)
            XCTAssertEqual(report.refusedCount, 7)
            XCTAssertEqual(sim.senderLinkOpenStats(forSenderLinkID: firstAttemptID)?.tcpConnectsStarted, 7)
            XCTAssertEqual(report.timeMs - openStartMs, 2_401 + 500)
            XCTAssertLessThan(report.timeMs - openStartMs, Timing.senderOpenTimeoutMs)
            XCTAssertLessThanOrEqual(sim.maxObservedConcurrentClientConnects, Timing.senderMaxParallelConnects)
        }

        // 9. Refusal rule (mixed non-refusal + 3 refusals): when connect #0 was evicted rather than refused,
        //    three subsequent refusals do NOT trigger early refusal, so the next connect succeeds on the same attempt!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0
            // Blackout drops #0 (1), #1 (401), #2 (801), and #0's retry (1001).
            // At 1201, #3 starts and evicts #0 (not refused!), then the next 3 SYNs to reach Mac are refused,
            // and the subsequent SYN succeeds on the SAME open attempt!
            config.blackouts = [BlackoutWindow(startMs: 0, networkReturnMs: 1_150, tunnelReturnDelayMs: 0)]
            config.refuseNextTcpConnects = 3

            let sim = TwoMachineSimulator(seed: 16_009, config: config)
            sim.bootBoth()
            sim.run(until: 6_000)
            sim.assertHealthyConnected()

            XCTAssertTrue(
                sim.openRefusalReports.isEmpty,
                "3 refusals after an evicted non-refused connect must NOT report early refusal"
            )
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.tcpConnectsRefused, 3)
            XCTAssertGreaterThanOrEqual(stats.tcpConnectsEvicted, 1)
            // Succeeded on the single initial open attempt (did not abort on the 3 refusals)!
            XCTAssertEqual(sim.totalTcpConnectsStarted, stats.tcpConnectsStarted)
        }

        // 10. Slow RTT (500 ms > 400 ms stagger) without refusal: connect #1 starts at +400 ms while #0 is in flight;
        //     #0 wins at +500 ms, #1 is closed at once, and late SYN-ACK from #1 does NOT send a duplicate Hello.
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 250 // 500 ms RTT
            config.jitterMs = 0
            config.lossRate = 0.0

            let sim = TwoMachineSimulator(seed: 16_010, config: config)
            sim.bootBoth()
            sim.run(until: 8_000)
            sim.assertHealthyConnected()
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.winningConnectIndex, 0)
            XCTAssertEqual(stats.tcpConnectsStarted, 2)
            XCTAssertEqual(stats.tcpConnectsClosedOnWin, 1)
            let hellos = sim.handshakeLegCompletions.filter { $0.leg == .hello }
            XCTAssertEqual(hellos.count, 1, "Closing losing connect must prevent duplicate Hello")
            XCTAssertLessThanOrEqual(sim.maxObservedConcurrentClientConnects, Timing.senderMaxParallelConnects)
            XCTAssertLessThanOrEqual(sim.maxObservedPendingConnections, Timing.maxPendingConnectionsPerSource)
        }

        // 11. Fourth-connect-success regression:
        //     At 500 ms RTT (> 400 ms stagger), connects #0, #1, #2 are refused while the fourth connect (#3,
        //     started at +1201 ms) is still open. Because open connects are waited for, #3 is NOT aborted when
        //     the third refusal arrives at +1301 ms; #3 completes at +1701 ms and wins on the SAME first attempt!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 250 // 500 ms RTT
            config.jitterMs = 0
            config.lossRate = 0.0
            config.refuseNextTcpConnects = 3

            let sim = TwoMachineSimulator(seed: 16_011, config: config)
            sim.bootBoth()
            sim.run(until: 100)
            guard let firstAttemptID = sim.sender.state.staged?.id else {
                return XCTFail("Expected first attempt in .opening")
            }
            let openStartMs = sim.senderLinkOpenStats(forSenderLinkID: firstAttemptID)!.openStartedAtMs

            // At +1500 ms, all 3 refusals have arrived (+501, +901, +1301), while connect #3 (+1201) is open.
            sim.run(until: openStartMs + 1_500)
            XCTAssertTrue(
                sim.openRefusalReports.isEmpty,
                "Fourth connect (#3) is still open; refusal must NOT be reported after 3 refusals"
            )
            XCTAssertEqual(sim.sender.state.staged?.id, firstAttemptID)
            XCTAssertEqual(sim.sender.state.staged?.phase, .opening)

            // Connect #3 succeeds at +1701 ms on the very first attempt and becomes the healthy active link!
            sim.run(until: 8_000)
            sim.assertHealthyConnected()
            XCTAssertTrue(sim.openRefusalReports.isEmpty)
            XCTAssertEqual(sim.sender.state.active?.id, firstAttemptID, "First open attempt must succeed via connect #3")
            let rID = sim.receiver.state.active!.id
            let stats = sim.linkStats(forReceiverLinkID: rID)!
            XCTAssertEqual(stats.winningConnectIndex, 3)
            XCTAssertEqual(stats.tcpConnectsRefused, 3)
            XCTAssertEqual(stats.tcpConnectsEvicted, 0)
            XCTAssertEqual(stats.tcpConnectsStarted, 5) // #0..#2 refused, #3 won at +1701, #4 started at +1601 & closed on win
            XCTAssertEqual(stats.tcpConnectsClosedOnWin, 1)
            XCTAssertEqual(stats.tcpConnectedAtMs! - openStartMs, 1_201 + 500)
            XCTAssertEqual(sim.totalTcpConnectsStarted, stats.tcpConnectsStarted, "No second open attempt may be needed")
            XCTAssertLessThanOrEqual(sim.maxObservedConcurrentClientConnects, Timing.senderMaxParallelConnects)
            XCTAssertLessThanOrEqual(sim.maxObservedPendingConnections, Timing.maxPendingConnectionsPerSource)
        }
    }

    // MARK: 13. Two-machine regression with asymmetric Mac verification loss

    func testTwoMachineAsymmetricMacVerificationLossRecoversViaNewLinkB() {
        var config = NetworkConfig()
        config.oneWayDelayMs = 40
        config.jitterMs = 0
        config.lossRate = 0.0

        let sim = TwoMachineSimulator(seed: 21_001, config: config)
        sim.bootBoth()
        sim.run(until: 3_000)
        sim.assertHealthyConnected()

        let oldSenderID = sim.sender.state.active!.id
        let oldReceiverID = sim.receiver.state.active!.id
        let oldSession = sim.sender.state.active!.session
        let rxBeforeLoss = sim.receiver.state.active!.rx

        // Mac alone loses selected-pair verification on A while iPad remains verified,
        // authenticated RTP continues increasing, and ctl continues delivering fresh acks with selected: false!
        sim.stepReceiver(
            .link(
                epoch: sim.receiver.state.epoch,
                id: oldReceiverID,
                .transport(iceConnected: true, dtlsConnected: true, selected: nil)
            )
        )
        XCTAssertNil(sim.receiver.routedLinkID)
        XCTAssertEqual(sim.receiver.state.active?.chosen, false)

        // Advance 600 ms: confirm RTP counts ARE still advancing and unselected health reached Sender.
        sim.run(until: 3_600)
        if let oldR = sim.receiver.state.active, oldR.id == oldReceiverID {
            XCTAssertGreaterThan(oldR.rx, rxBeforeLoss, "Authenticated RTP must continue advancing while unverified")
        }
        XCTAssertEqual(sim.sender.state.active?.id, oldSenderID)

        // Within ~5 s (3 s watchdog + ~1 s replacement handshake), Sender MUST have opened B and recovered!
        sim.markHealPoint(at: 3_600)
        let routeGenBeforeRecovery = sim.currentRouteGeneration
        sim.run(until: 12_000)
        sim.assertHealthyConnected()
        XCTAssertNotEqual(
            sim.sender.state.active?.session,
            oldSession,
            "Sender must recover via replacement link B instead of staying stuck on unselected incumbent A"
        )
        XCTAssertNotEqual(sim.receiver.routedLinkID, oldReceiverID)
        XCTAssertNotEqual(sim.currentRouteGeneration, routeGenBeforeRecovery)
        XCTAssertGreaterThanOrEqual(
            sim.postHealAudibleMarkerCount(linkID: sim.receiver.routedLinkID!, routeGeneration: sim.currentRouteGeneration),
            6,
            "Replacement link B must produce fresh audible markers created after recovery on its route generation"
        )
        XCTAssertTrue(sim.sender.isSending)
    }

    // MARK: 14. Strict increasing audible marker ordering under jitter

    func testPlayoutPreservesStrictIncreasingMarkerOrderUnderJitter() {
        // Test across multiple seeds with 10 ms jitter (where packet #1 can get +10 ms jitter and packet #2 +0 ms jitter):
        // under the old playout model, dropping 20 ms priming on packet #2 let packet #2 exit BEFORE packet #1!
        for seed: UInt64 in 26_001...26_030 {
            var config = NetworkConfig()
            config.oneWayDelayMs = 125
            config.jitterMs = 10
            config.lossRate = 0.0

            let sim = TwoMachineSimulator(seed: seed, config: config)
            sim.bootBoth()
            sim.run(until: 3_000)
            sim.assertHealthyConnected()

            let exits = sim.audibleMarkerExits
            XCTAssertGreaterThan(exits.count, 20)
            for i in 1..<exits.count where exits[i].linkID == exits[i - 1].linkID && exits[i].routeGeneration == exits[i - 1].routeGeneration {
                XCTAssertGreaterThan(
                    exits[i].markerID,
                    exits[i - 1].markerID,
                    "Seed \(seed): audible marker \(exits[i].markerID) exited after \(exits[i - 1].markerID) (out-of-order playout!)"
                )
                XCTAssertGreaterThanOrEqual(
                    exits[i].audibleMs,
                    exits[i - 1].audibleMs,
                    "Seed \(seed): audible timestamps decreased (\(exits[i - 1].audibleMs) -> \(exits[i].audibleMs))"
                )
            }
        }
    }

    // MARK: 15. Zero audible markers, leading silence, and trailing silence

    func testSilenceTrackerMustNotReportZeroSilencesWhenNothingWasAudible() {
        // 1. Broken playout stage producing zero audible markers over a 10 s run MUST report the full
        //    established-stream observation window as silence, NOT an empty list!
        var config = NetworkConfig()
        config.oneWayDelayMs = 40
        config.jitterMs = 0
        config.lossRate = 0.0
        config.playout.dropAllPlayoutOutput = true

        let sim = TwoMachineSimulator(seed: 25_001, config: config)
        sim.bootBoth()
        sim.run(until: 10_000)

        XCTAssertEqual(sim.totalAudibleAudioMarkers, 0)
        XCTAssertGreaterThan(sim.totalRoutedAudioPackets, 0)
        let summary = sim.audibleSilenceSummary(through: 10_000)
        XCTAssertEqual(summary.markerCount, 0)
        XCTAssertGreaterThan(summary.observedMs, 8_000)
        XCTAssertEqual(summary.longestGapMs, summary.observedMs)
        XCTAssertEqual(summary.silencesOverThresholdMs, [summary.observedMs])

        // 2. Leading silence (> 1 s before first marker) and trailing silence (> 1 s after last marker).
        var tracker = StreamSilenceTracker(silenceThresholdMs: 1_000)
        tracker.beginWindowIfNeeded(at: 1_000)
        tracker.recordMarker(at: 2_600) // 1600 ms leading silence
        tracker.recordMarker(at: 2_620) // 20 ms normal frame spacing
        let leadTrail = tracker.summarize(through: 4_500) // 1880 ms trailing silence
        XCTAssertEqual(leadTrail.observedMs, 3_500)
        XCTAssertEqual(leadTrail.markerCount, 2)
        XCTAssertEqual(leadTrail.longestGapMs, 1_880)
        XCTAssertEqual(leadTrail.silencesOverThresholdMs.sorted(), [1_600, 1_880])
    }

    // MARK: 16. Non-watchdog recovery does not satisfy over-3-second loss proof

    func testOverThreeSecondWatchdogProofDistinguishesWatchdogFromUnrelatedRecovery() {
        var config = NetworkConfig()
        config.oneWayDelayMs = 40
        config.jitterMs = 0
        config.lossRate = 0.0

        let sim = TwoMachineSimulator(seed: 27_001, config: config)
        sim.bootBoth()
        sim.run(until: 3_000)
        sim.assertHealthyConnected()

        let originalID = sim.sender.state.active!.id
        // Unrelated recovery: close link A directly (NOT via a >3000 ms health watchdog expiry!).
        sim.stepSender(.link(epoch: sim.sender.state.epoch, id: originalID, .closed(.timeout)))
        sim.run(until: 8_000)
        sim.assertHealthyConnected()

        XCTAssertGreaterThanOrEqual(sim.needlessRecoveryEntries, 1)
        // Watchdog-expiry proof MUST recognize that NO watchdog expiry caused this recovery!
        let watchdogInitiated = sim.senderWatchdogExpiries.first { $0.linkID == originalID && $0.initiatedRecovery }
        XCTAssertNil(watchdogInitiated, "Direct link closure must not masquerade as a 3000 ms watchdog expiration")
    }

    // MARK: 17. Post-heal fresh playout proof excludes pre-heal in-flight & prior-generation markers

    func testPostHealMarkersExcludePreHealInFlightAndPriorRouteGenerationFrames() {
        // 1. At 130 ms one-way delay, >= 6 frames captured BEFORE `healAtMs` are still in flight at `healAtMs`
        //    and exit playout AFTER `healAtMs`. Blocking all frames created after `healAtMs` MUST yield 0 fresh
        //    post-heal markers (even though totalAudibleAudioMarkers still rises by >= 6 after `healAtMs`)!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 130
            config.jitterMs = 0
            config.lossRate = 0.0

            let sim = TwoMachineSimulator(seed: 28_001, config: config)
            sim.bootBoth()
            let healAtMs: UInt64 = 5_000
            sim.run(until: healAtMs)
            sim.assertHealthyConnected()

            let routedID = sim.receiver.routedLinkID!
            let routeGen = sim.currentRouteGeneration
            let audibleBeforeHeal = sim.totalAudibleAudioMarkers
            sim.markHealPoint(at: healAtMs)
            // Allow every pre-heal frame (`createdAtMs <= healAtMs`) to finish transit and play out,
            // while dropping every frame captured strictly after `healAtMs`.
            sim.config.playout.dropFramesCreatedAfterMs = healAtMs

            sim.run(until: healAtMs + 2_000)

            let preHealMarkersExitingAfterHeal = sim.totalAudibleAudioMarkers - audibleBeforeHeal
            XCTAssertGreaterThanOrEqual(
                preHealMarkersExitingAfterHeal,
                6,
                "At 130 ms one-way delay, >= 6 pre-heal frames should still exit playout after healAtMs (got \(preHealMarkersExitingAfterHeal))"
            )
            XCTAssertEqual(
                sim.postHealAudibleMarkerCount(linkID: routedID, routeGeneration: routeGen),
                0,
                "Pre-heal frames captured at or before healAtMs must NOT count toward post-heal playout proof"
            )
        }

        // 2. Prior route generation frames exiting the 14 ms device buffer after a route detach/re-route
        //    MUST NOT count toward the new route generation's post-heal marker count!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0

            let sim = TwoMachineSimulator(seed: 28_002, config: config)
            sim.bootBoth()
            sim.run(until: 4_000)
            sim.assertHealthyConnected()

            let routedID = sim.receiver.routedLinkID!
            let gen1 = sim.currentRouteGeneration
            let healAtMs: UInt64 = 4_000
            sim.markHealPoint(at: healAtMs)

            // Let fresh post-heal frames flow on gen1 so frames are both exiting and in the 14 ms device buffer.
            sim.run(until: 4_500)
            let gen1FreshCount = sim.postHealAudibleMarkerCount(linkID: routedID, routeGeneration: gen1)
            XCTAssertGreaterThanOrEqual(gen1FreshCount, 6)

            // Detach route via capture pause (advances routeGeneration to gen2) while Mac output stays running,
            // then resume so the same link re-routes on gen3.
            let ep = sim.sender.state.epoch
            sim.stepSender(.capture(ep, .interrupted))
            sim.run(until: 4_800)
            XCTAssertNil(sim.receiver.routedLinkID)
            let genWhilePaused = sim.currentRouteGeneration
            XCTAssertGreaterThan(genWhilePaused, gen1)
            let gen1FrozenCount = sim.postHealAudibleMarkerCount(linkID: routedID, routeGeneration: gen1)
            XCTAssertGreaterThanOrEqual(gen1FrozenCount, gen1FreshCount)

            // Even if any gen1 frames exited the 14 ms device buffer after detach, genWhilePaused has 0 markers.
            XCTAssertEqual(sim.postHealAudibleMarkerCount(linkID: routedID, routeGeneration: genWhilePaused), 0)

            // Resume -> same link re-routes on a brand new routeGeneration (gen3 > genWhilePaused > gen1).
            // Before any gen3 frame has finished playout, gen3 MUST start at 0 even though gen1 already had >= 6!
            sim.stepSender(.capture(ep, .running))
            var reroutedAt: UInt64? = nil
            var t: UInt64 = 4_800
            while t < 6_000 {
                t += 10
                sim.run(until: t)
                if sim.receiver.routedLinkID == routedID && sim.currentRouteGeneration > genWhilePaused {
                    reroutedAt = t
                    break
                }
            }
            guard let reroutedAt else {
                return XCTFail("Expected link to re-route after resuming from pause")
            }
            let gen3 = sim.currentRouteGeneration
            XCTAssertGreaterThan(gen3, genWhilePaused)
            XCTAssertEqual(
                sim.postHealAudibleMarkerCount(linkID: routedID, routeGeneration: gen3),
                0,
                "New routeGeneration \(gen3) on same linkID must start at 0 and never inherit gen1's \(gen1FrozenCount) markers"
            )

            // Once gen3 frames flow through playout, gen3 accumulates its own fresh post-heal markers.
            sim.run(until: reroutedAt + 1_000)
            XCTAssertGreaterThanOrEqual(
                sim.postHealAudibleMarkerCount(linkID: routedID, routeGeneration: gen3),
                6
            )
            // And gen1's count stays frozen after detach (gen3 frames never increment gen1).
            XCTAssertEqual(sim.postHealAudibleMarkerCount(linkID: routedID, routeGeneration: gen1), gen1FrozenCount)
        }
    }

    // MARK: - Two-Machine Revocation Proof (Immediate Revoked Bye Halt + Zero-Audio Refusal Streak)

    func testRevokedByeHaltsImmediatelyAndLostByeRefusalStreakSendsZeroAudio() {
        // Part A: Connected link -> Mac revokes credential -> authenticated bye("revoked") halts Sender immediately!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0
            let sim = TwoMachineSimulator(seed: 19_001, config: config)
            sim.bootBoth()
            sim.run(until: 3_000)
            sim.assertHealthyConnected()

            sim.stepReceiver(.credential(active: nil))
            XCTAssertNil(sim.receiver.routedLinkID)

            // Bye("revoked") arrives in ~40 ms -> Sender halts well under 500 ms (NOT 15 s!).
            sim.run(until: 3_500)
            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 1)
            XCTAssertFalse(sim.sender.state.wanted, "Authenticated bye(\"revoked\") must halt Sender immediately")
            XCTAssertNil(sim.sender.state.active)
            XCTAssertNil(sim.sender.state.staged)
            XCTAssertTrue(sim.sender.state.alarms.isEmpty, "No retry or timer may survive revoked halt")
            XCTAssertEqual(sim.sender.state.revision, TestFixtures.revision1, "Credential must be kept")
            XCTAssertTrue(sim.sender.state.message?.contains("pair again or tap Start") == true)
            XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty)
        }

        // Part B: Lost bye("revoked") -> 15 s refusal streak -> PROVE zero audio transmitted while unverified!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 40
            config.jitterMs = 0
            config.lossRate = 0.0
            let sim = TwoMachineSimulator(seed: 19_002, config: config)
            sim.bootBoth()
            sim.run(until: 3_000)
            sim.assertHealthyConnected()

            // Drop Receiver->Sender control so bye("revoked") is LOST, revoke on Mac, and close Sender's transport
            // so no link is verified when refusal retries begin.
            sim.faults.dropReceiverToSenderCtl = true
            let oldSenderLink = sim.sender.state.active!.id
            sim.stepReceiver(.credential(active: nil))
            sim.stepSender(.link(epoch: sim.sender.state.epoch, id: oldSenderLink, .closed(.unavailable)))

            // Re-enable control delivery for any subsequent connections (though Mac will refuse Hello with notRecognised).
            sim.faults.dropReceiverToSenderCtl = false

            let rtpBeforeRefusalStreak = sim.totalSenderAudioRTPSent
            var sawRefusalStreak = false
            var haltedAtMs: UInt64? = nil

            var t: UInt64 = 3_000
            while t < 25_000 {
                t += 50
                sim.run(until: t)
                if !sim.sender.state.refusals.isEmpty {
                    sawRefusalStreak = true
                    let anyVerified = (sim.sender.state.active?.isVerified == true) || (sim.sender.state.staged?.isVerified == true)
                    XCTAssertFalse(anyVerified, "No link can verify under revoked credential")
                    XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty, "Zero gates may open during unverified refusal streak")
                    XCTAssertFalse(sim.sender.isSending(at: sim.nowMs))
                    XCTAssertEqual(
                        sim.totalSenderAudioRTPSent,
                        rtpBeforeRefusalStreak,
                        "Zero audio RTP packets may be sent during unverified refusal streak (t=\(sim.nowMs))"
                    )
                }
                if !sim.sender.state.wanted {
                    haltedAtMs = sim.nowMs
                    break
                }
            }

            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0, "Lost bye must not be counted as delivered")
            XCTAssertTrue(sawRefusalStreak, "Must have exercised the 15 s refusal streak after lost bye")
            XCTAssertNotNil(haltedAtMs, "Sender must halt after >= 15 s refusal streak")
            XCTAssertGreaterThanOrEqual((haltedAtMs ?? 0) - 3_000, Timing.senderRefusalHaltSpanMs)
            XCTAssertEqual(sim.totalSenderAudioRTPSent, rtpBeforeRefusalStreak, "Zero audio packets sent across entire refusal streak")
            XCTAssertEqual(sim.sender.state.message, "Pair again or tap Start to retry")
            XCTAssertEqual(sim.sender.state.revision, TestFixtures.revision1, "Credential must be kept")
        }
    }

    // MARK: - Two-Machine Callback Order Tests (Transport-First & ChannelOpen-First)

    func testTwoMachine_BothCallbackOrdersConnectAndHaltOnEarlyRevokedBye() {
        // 1. Normal connection succeeds in BOTH callback orders, and channelOpenBeforeTransport
        //    never sends audio or opens gate before positive transport verification arrives!
        for order in [SenderCallbackOrder.transportBeforeChannelOpen, .channelOpenBeforeTransport(transportDelayMs: 250)] {
            var config = NetworkConfig()
            config.oneWayDelayMs = 30
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = order
            let sim = TwoMachineSimulator(seed: 20_001, config: config)
            sim.bootBoth()

            if case .channelOpenBeforeTransport = order {
                // Step incrementally until Sender's channel opens (before transport verification) and verify ZERO audio left!
                var sawOpenBeforeVerify = false
                var t: UInt64 = 0
                while t < 3_000 {
                    t += 5
                    sim.run(until: t)
                    if let s = sim.sender.state.staged, s.channel && !s.isVerified {
                        sawOpenBeforeVerify = true
                        XCTAssertFalse(s.dtls, "No positive DTLS transport observation should have arrived yet")
                        XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty, "Gate must stay closed before positive transport verification")
                        XCTAssertEqual(sim.totalSenderAudioRTPSent, 0, "Zero audio RTP may leave before media verification")
                        break
                    }
                }
                XCTAssertTrue(sawOpenBeforeVerify, "Must observe channelOpen before positive transport verification")
            }

            sim.run(until: 3_000)
            sim.assertHealthyConnected()
        }

        // 2. Revocation arriving AFTER .channelOpen and BEFORE positive .transport(dtlsConnected: true, selected: boundary)
        //    MUST halt Sender immediately (with zero gate opens and zero audio sent on that link)!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 30
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = .channelOpenBeforeTransport(transportDelayMs: 600)
            let sim = TwoMachineSimulator(seed: 20_002, config: config)
            sim.bootBoth()

            // Run until Sender's .channelOpen arrives while .transport(dtlsConnected: true) is still 600 ms away.
            var revokedAtMs: UInt64? = nil
            var t: UInt64 = 0
            while t < 3_000 {
                t += 5
                sim.run(until: t)
                if let s = sim.sender.state.staged, s.committed && s.channel && !s.dtls && !s.isVerified {
                    revokedAtMs = t
                    XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty)
                    XCTAssertEqual(sim.totalSenderAudioRTPSent, 0)
                    sim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            guard let revokedAtMs else {
                return XCTFail("Expected Sender link with channelOpen before transport verification")
            }

            // bye("revoked") arrives in ~30 ms — well before the 600 ms delayed transport verification!
            sim.run(until: revokedAtMs + 200)
            sim.assertSafetyInvariants()
            XCTAssertFalse(sim.sender.state.wanted, "Sender must halt immediately on bye(\"revoked\") before transport verification")
            XCTAssertNil(sim.sender.state.active)
            XCTAssertNil(sim.sender.state.staged)
            XCTAssertTrue(sim.sender.state.alarms.isEmpty)
            XCTAssertEqual(sim.totalSenderAudioRTPSent, 0, "Zero audio RTP may ever leave on revoked unverified link")
            XCTAssertEqual(sim.sender.state.message, "Mac revoked pairing — pair again or tap Start to retry")
            XCTAssertEqual(sim.sender.state.revision, TestFixtures.revision1, "Credential must be kept")
        }

        // 3. Same callback order (channelOpen BEFORE transport) on a STAGED replacement B while incumbent A exists:
        //    revocation arriving on unverified B MUST halt Sender immediately AND close incumbent A!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = .transportBeforeChannelOpen
            let sim = TwoMachineSimulator(seed: 20_003, config: config)
            sim.bootBoth()
            sim.run(until: 3_000)
            sim.assertHealthyConnected()
            let aID = sim.sender.state.active!.id

            // Kill incumbent A's UDP media/ctl path so A can neither win the race nor receive its own bye("revoked");
            // switch to channelOpenBeforeTransport for replacement B and let A's watchdog naturally start seeking B!
            sim.killCurrentMediaPaths()
            sim.config.senderCallbackOrder = .channelOpenBeforeTransport(transportDelayMs: 600)

            // Wait until A's watchdog expires, replacement B is allocated, commits, and opens .channelOpen
            // while B is still unverified (dtls == false) and incumbent A is still alive!
            var revokedAtMs: UInt64? = nil
            var t = sim.nowMs
            while t < sim.nowMs + 6_000 {
                t += 5
                sim.run(until: t)
                if let b = sim.sender.state.staged, b.committed && b.channel && !b.dtls && !b.isVerified {
                    revokedAtMs = t
                    XCTAssertEqual(sim.sender.state.active?.id, aID, "Incumbent A must still exist when B opens ctl")
                    // Only B's bye("revoked") can reach Sender (A's path is dead); B has no positive transport yet!
                    sim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            guard let revokedAtMs else {
                return XCTFail("Expected staged replacement B with channelOpen before transport verification")
            }

            sim.run(until: revokedAtMs + 200)
            sim.assertSafetyInvariants()
            XCTAssertFalse(sim.sender.state.wanted, "Staged B bye(\"revoked\") before transport must halt Sender and close incumbent A")
            XCTAssertNil(sim.sender.state.active)
            XCTAssertNil(sim.sender.state.staged)
            XCTAssertTrue(sim.sender.state.alarms.isEmpty)
            XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty)
            XCTAssertEqual(sim.sender.state.message, "Mac revoked pairing — pair again or tap Start to retry")
            XCTAssertEqual(sim.sender.terminalReason, .revokedByMac)
        }
    }

    // MARK: - Two-Machine Simulation with Channel & Controls Arriving During `.applying`

    func testApplyingTimeChannelAndControls_SuccessFailureAndInterveningClosure() {
        // 1. Successful `.applied(.success)` WITHOUT revocation in both callback orders:
        //    `.channelOpen` and early `health(seq: >=1, ack: 0, ...)` arrive while Sender is still `.applying`.
        //    Verify early health receipt while `seen == 0` during `.applying`, then inspect Sender IMMEDIATELY
        //    after `.applied(.success)` — before any subsequent health report can arrive — asserting the exact
        //    replayed `seen`, `ack`, `rx`, `chosen`, `output`, `lastReport`, and echoed state ack!
        let replayOrders: [(order: SenderCallbackOrder, applyDelayMs: UInt64, expectImmediateStateEcho: Bool)] = [
            (.transportBeforeChannelOpen, 700, true),
            (.channelOpenBeforeTransport(transportDelayMs: 1_500), 700, false),
        ]
        for (idx, spec) in replayOrders.enumerated() {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = spec.order
            config.senderApplySchedule = .concurrentWithICE(applyDelayMs: spec.applyDelayMs, outcome: .success)

            let sim = TwoMachineSimulator(seed: 70_001 + UInt64(idx), config: config)
            sim.bootBoth()

            var sawEarlyHealthDuringApplying = false
            var t: UInt64 = 0
            while t < 3_000 {
                t += 5
                sim.run(until: t)
                if let s = sim.sender.state.staged,
                   s.phase == .applying,
                   !s.committed,
                   s.channel,
                   !sim.observedApplyingHealthReceipts.isEmpty
                {
                    sawEarlyHealthDuringApplying = true
                    XCTAssertEqual(s.seen, 0, "Schedule \(spec.order): buffered health must not apply before commit")
                    XCTAssertNil(s.lastReport, "Schedule \(spec.order): lastReport must remain nil before commit")
                    XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty, "Gate must stay closed during .applying")
                    XCTAssertEqual(sim.totalSenderAudioRTPSent, 0, "Zero audio may leave during .applying")
                    break
                }
            }
            XCTAssertTrue(
                sawEarlyHealthDuringApplying,
                "Schedule \(spec.order): must observe at least one early health report arriving while still in .applying"
            )

            // Advance in 1 ms steps ONLY until `.applied(.success(()))` fires — before any later health report arrives!
            while sim.lastCommittedApplyingSnapshot == nil && t < 3_000 {
                t += 1
                sim.run(until: t)
            }
            guard let snap = sim.lastCommittedApplyingSnapshot else {
                return XCTFail("Schedule \(spec.order): expected .applied(.success) commit snapshot")
            }
            guard let lastEarly = sim.observedApplyingHealthReceipts.last else {
                return XCTFail("Schedule \(spec.order): expected recorded early applying-time health receipt")
            }
            XCTAssertGreaterThanOrEqual(lastEarly.seq, 1)
            XCTAssertEqual(lastEarly.ack, 0)
            XCTAssertLessThan(lastEarly.receivedAtMs, snap.timeMs, "Early health must have arrived strictly before .applied(.success)")
            XCTAssertEqual(snap.linkID, lastEarly.linkID)
            XCTAssertEqual(snap.seen, lastEarly.seq, "Schedule \(spec.order): immediate post-apply seen must match buffered early health seq")
            XCTAssertEqual(snap.ack, lastEarly.ack, "Schedule \(spec.order): immediate post-apply ack must match buffered early health ack")
            XCTAssertEqual(snap.rx, lastEarly.rx, "Schedule \(spec.order): immediate post-apply rx must match buffered early health rx")
            XCTAssertEqual(snap.chosen, lastEarly.selected, "Schedule \(spec.order): immediate post-apply chosen must match buffered early health selected")
            XCTAssertEqual(snap.output, lastEarly.output, "Schedule \(spec.order): immediate post-apply output must match buffered early health output")
            XCTAssertEqual(snap.lastReport, snap.timeMs, "Schedule \(spec.order): immediate post-apply lastReport must reflect replay at commit time")
            if spec.expectImmediateStateEcho {
                XCTAssertEqual(
                    snap.firstSentStateAck,
                    lastEarly.seq,
                    "Schedule \(spec.order): first outgoing .state emitted on verified commit must echo replayed health seq"
                )
            }
            // Verify live staged slot at this exact instant (before any subsequent report arrives) matches too!
            if let liveStaged = sim.sender.state.staged, liveStaged.id == snap.linkID {
                XCTAssertEqual(liveStaged.seen, lastEarly.seq)
                XCTAssertEqual(liveStaged.output, lastEarly.output)
                XCTAssertEqual(liveStaged.chosen, lastEarly.selected)
                XCTAssertEqual(liveStaged.rx, lastEarly.rx)
                XCTAssertEqual(liveStaged.lastReport, snap.timeMs)
            } else {
                XCTFail("Schedule \(spec.order): expected staged link immediately after commit")
            }

            sim.run(until: 4_000)
            sim.assertHealthyConnected()
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)
            XCTAssertEqual(sim.observedApplyingRevokedByeReceiptCount, 0)
        }

        // 2. Successful `.applied(.success)` WITH revocation arriving during `.applying` (both callback orders):
        //    Sender buffers `bye("revoked")` during `.applying`, simulator records receipt without prematurely
        //    counting it before commit, then `.applied(.success)` counts it as an effective revocation and halts
        //    Sender immediately with zero gate opens and zero audio sent!
        for (idx, order) in [SenderCallbackOrder.transportBeforeChannelOpen, .channelOpenBeforeTransport(transportDelayMs: 1_500)].enumerated() {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = order
            config.senderApplySchedule = .concurrentWithICE(applyDelayMs: 900, outcome: .success)

            let sim = TwoMachineSimulator(seed: 70_101 + UInt64(idx), config: config)
            sim.bootBoth()

            var revokedAtMs: UInt64? = nil
            var t: UInt64 = 0
            while t < 2_000 {
                t += 5
                sim.run(until: t)
                if let s = sim.sender.state.staged, s.phase == .applying, !s.committed, s.channel {
                    revokedAtMs = t
                    sim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            guard let revokedAtMs else {
                return XCTFail("Schedule \(order): expected .channelOpen during .applying")
            }

            // Advance 100 ms so `bye("revoked")` arrives while Sender is STILL in `.applying` (apply completes ~600 ms later).
            sim.run(until: revokedAtMs + 100)
            XCTAssertTrue(sim.sender.state.wanted, "Sender must buffer during .applying and wait for .applied")
            XCTAssertEqual(sim.sender.state.staged?.phase, .applying)
            XCTAssertEqual(sim.observedApplyingRevokedByeReceiptCount, 1, "Authenticated applying-time bye receipt must be recorded")
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0, "Applying-time bye must NOT be counted as effective before commit")
            XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty)
            XCTAssertEqual(sim.totalSenderAudioRTPSent, 0)

            // Advance past `.applied(.success)` -> effective revocation counted and Sender halts at once!
            sim.run(until: revokedAtMs + 1_200)
            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.effectiveApplyingRevokedByeCount, 1)
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 1)
            XCTAssertEqual(sim.discardedApplyingRevokedByeCount, 0)
            XCTAssertFalse(sim.sender.state.wanted, "Buffered bye(\"revoked\") must halt immediately upon .applied(.success)")
            XCTAssertEqual(sim.sender.terminalReason, .revokedByMac)
            XCTAssertEqual(sim.senderInvariantChecker.lastHaltCause, "revoked bye")
            XCTAssertEqual(sim.sender.state.message, "Mac revoked pairing — pair again or tap Start to retry")
            XCTAssertEqual(sim.totalSenderAudioRTPSent, 0, "Zero audio RTP may ever leave on revoked applying link")
            XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty)
            XCTAssertEqual(sim.sender.state.revision, TestFixtures.revision1, "Credential must be kept")
        }

        // 3. Failed `.applied(.failure(.malformed))` AFTER `bye("revoked")` arrived during `.applying`:
        //    Buffered bye MUST be discarded (NOT counted as effective revocation), Sender MUST NOT halt on it,
        //    retries against revoked Mac, sends zero audio, and halts only after the 15 s notRecognised threshold!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = .channelOpenBeforeTransport(transportDelayMs: 1_500)
            config.senderApplySchedule = .concurrentWithICE(
                applyDelayMs: 900,
                outcome: .failure(.malformed),
                oneShot: true
            )

            let sim = TwoMachineSimulator(seed: 70_201, config: config)
            sim.bootBoth()

            var revokedAtMs: UInt64? = nil
            var t: UInt64 = 0
            while t < 2_000 {
                t += 5
                sim.run(until: t)
                if let s = sim.sender.state.staged, s.phase == .applying, !s.committed, s.channel {
                    revokedAtMs = t
                    sim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            guard let revokedAtMs else {
                return XCTFail("Expected .channelOpen during .applying for failure test")
            }

            // Confirm bye arrived during .applying.
            sim.run(until: revokedAtMs + 100)
            XCTAssertEqual(sim.observedApplyingRevokedByeReceiptCount, 1)
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)

            // Advance just past `.applied(.failure(.malformed))` -> buffered bye discarded, Sender stays wanted!
            sim.run(until: revokedAtMs + 1_100)
            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.effectiveApplyingRevokedByeCount, 0)
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)
            XCTAssertEqual(sim.discardedApplyingRevokedByeCount, 1)
            XCTAssertTrue(sim.sender.state.wanted, "Failed .applied must discard buffered bye and keep retrying")
            XCTAssertNil(sim.sender.terminalReason)
            XCTAssertEqual(sim.totalSenderAudioRTPSent, 0)

            // Run through 15 s refusal streak -> halts via repeated notRecognised refusals!
            sim.run(until: revokedAtMs + 25_000)
            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)
            XCTAssertFalse(sim.sender.state.wanted)
            XCTAssertEqual(sim.sender.terminalReason, .repeatedlyRefused)
            XCTAssertEqual(sim.senderInvariantChecker.lastHaltCause, "repeated notRecognised refusals")
            XCTAssertEqual(sim.sender.state.message, "Pair again or tap Start to retry")
            XCTAssertGreaterThanOrEqual(sim.senderHaltedAtMs ?? 0, revokedAtMs + Timing.senderRefusalHaltSpanMs)
            XCTAssertEqual(sim.totalSenderAudioRTPSent, 0)
            XCTAssertEqual(sim.sender.state.revision, TestFixtures.revision1)
        }

        // 4. Intervening `.closed(.unavailable)` AFTER `bye("revoked")` arrived during `.applying` and BEFORE
        //    `.applied(.success)` fires: buffered bye MUST be discarded, stale `.applied(.success)` ignored,
        //    receipt NOT counted as effective revocation, and Sender halts only via the 15 s refusal threshold!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = .channelOpenBeforeTransport(transportDelayMs: 1_500)
            config.senderApplySchedule = .concurrentWithICE(
                applyDelayMs: 900,
                outcome: .success,
                closeAfterChannelOpenMs: 150,
                closeFailure: .unavailable,
                oneShot: true
            )

            let sim = TwoMachineSimulator(seed: 70_301, config: config)
            sim.bootBoth()

            var revokedAtMs: UInt64? = nil
            var t: UInt64 = 0
            while t < 2_000 {
                t += 5
                sim.run(until: t)
                if let s = sim.sender.state.staged, s.phase == .applying, !s.committed, s.channel {
                    revokedAtMs = t
                    sim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            guard let revokedAtMs else {
                return XCTFail("Expected .channelOpen during .applying for intervening closure test")
            }

            // Confirm bye arrived before the +150 ms intervening closure.
            sim.run(until: revokedAtMs + 80)
            XCTAssertEqual(sim.observedApplyingRevokedByeReceiptCount, 1)
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)

            // Advance past +150 ms closure AND past the +900 ms stale `.applied(.success)`!
            sim.run(until: revokedAtMs + 1_100)
            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.effectiveApplyingRevokedByeCount, 0)
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)
            XCTAssertEqual(sim.discardedApplyingRevokedByeCount, 1)
            XCTAssertTrue(sim.sender.state.wanted, "Intervening closure before commit must discard buffered bye")
            XCTAssertNil(sim.sender.terminalReason)
            XCTAssertEqual(sim.totalSenderAudioRTPSent, 0)

            // Run through 15 s refusal streak -> halts via repeated notRecognised refusals!
            sim.run(until: revokedAtMs + 25_000)
            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)
            XCTAssertFalse(sim.sender.state.wanted)
            XCTAssertEqual(sim.sender.terminalReason, .repeatedlyRefused)
            XCTAssertEqual(sim.senderInvariantChecker.lastHaltCause, "repeated notRecognised refusals")
            XCTAssertEqual(sim.sender.state.message, "Pair again or tap Start to retry")
            XCTAssertGreaterThanOrEqual(sim.senderHaltedAtMs ?? 0, revokedAtMs + Timing.senderRefusalHaltSpanMs)
            XCTAssertEqual(sim.totalSenderAudioRTPSent, 0)
            XCTAssertEqual(sim.sender.state.revision, TestFixtures.revision1)
        }

        // 5. Intervening closure during `.applying` WITHOUT revocation -> recovers cleanly and connects on retry!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = .transportBeforeChannelOpen
            config.senderApplySchedule = .concurrentWithICE(
                applyDelayMs: 900,
                outcome: .success,
                closeAfterChannelOpenMs: 80,
                closeFailure: .unavailable,
                oneShot: true
            )

            let sim = TwoMachineSimulator(seed: 70_401, config: config)
            sim.bootBoth()
            sim.run(until: 5_000)
            sim.assertHealthyConnected()
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)
        }

        // 6. Staged replacement B while incumbent A exists (A's path dead): `bye("revoked")` arrives on B
        //    during `.applying` (before transport verification) -> `.applied(.success)` counts it as an effective
        //    revocation and halts Sender immediately, closing BOTH incumbent A and staged B with zero audio on B!
        do {
            var config = NetworkConfig()
            config.oneWayDelayMs = 25
            config.jitterMs = 0
            config.lossRate = 0.0
            config.senderCallbackOrder = .transportBeforeChannelOpen
            config.senderApplySchedule = .completeBeforeICE

            let sim = TwoMachineSimulator(seed: 70_501, config: config)
            sim.bootBoth()
            sim.run(until: 3_000)
            sim.assertHealthyConnected()
            let aID = sim.sender.state.active!.id

            sim.killCurrentMediaPaths()
            sim.config.senderCallbackOrder = .channelOpenBeforeTransport(transportDelayMs: 1_500)
            sim.config.senderApplySchedule = .concurrentWithICE(applyDelayMs: 900, outcome: .success)

            var revokedAtMs: UInt64? = nil
            var t = sim.nowMs
            while t < sim.nowMs + 6_000 {
                t += 5
                sim.run(until: t)
                if let b = sim.sender.state.staged, b.phase == .applying, !b.committed, b.channel {
                    revokedAtMs = t
                    XCTAssertEqual(sim.sender.state.active?.id, aID, "Incumbent A must still exist while B is applying")
                    sim.stepReceiver(.credential(active: nil))
                    break
                }
            }
            guard let revokedAtMs else {
                return XCTFail("Expected staged replacement B with .channelOpen during .applying while incumbent A exists")
            }

            sim.run(until: revokedAtMs + 100)
            XCTAssertTrue(sim.sender.state.wanted)
            XCTAssertEqual(sim.observedApplyingRevokedByeReceiptCount, 1)
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 0)

            sim.run(until: revokedAtMs + 1_200)
            sim.assertSafetyInvariants()
            XCTAssertEqual(sim.effectiveApplyingRevokedByeCount, 1)
            XCTAssertEqual(sim.deliveredAuthenticatedRevokedByeCount, 1)
            XCTAssertFalse(sim.sender.state.wanted)
            XCTAssertNil(sim.sender.state.active)
            XCTAssertNil(sim.sender.state.staged)
            XCTAssertTrue(sim.senderInvariantChecker.openGates.isEmpty)
            XCTAssertEqual(sim.sender.terminalReason, .revokedByMac)
            XCTAssertEqual(sim.sender.state.message, "Mac revoked pairing — pair again or tap Start to retry")
        }
    }
}
