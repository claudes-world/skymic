// SPDX-License-Identifier: MIT

import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Explicit teardown lifecycle state for `RTCLink`.
public enum RTCLinkCloseState: Int32, Equatable, Sendable {
    case open = 0
    case closing = 1
    case closed = 2
}

/// Negotiation phases exposed to deterministic teardown tests.
internal enum TestingNegotiationPhase: Equatable, Sendable {
    case gatheringLocalOffer
    case applyingAnswer
}

/// Internal connection-setup milestones exposed strictly for test-target latency benchmarks.
internal enum RTCLinkMilestone: Equatable, Sendable {
    case remoteDescriptionSet
    case answerApplied
    case pairSelected
    case dtlsConnected
    case statsDispatched
    case statsCompleted
    case boundaryVerified
    case audioGateOpened
    case ctlOpen
    case firstAudioRtpReceived
    case firstPositivePackets
}

/// Role of a single isolated WebRTC link.
public enum RTCLinkRole: Equatable, Sendable {
    /// iPad audio sender (`a=sendonly` audio, creates `ctl` data channel).
    case sender
    /// Mac audio receiver (`a=recvonly` audio, accepts `ctl` data channel).
    case receiver
}

/// Configuration for `RTCLink`.
public struct RTCLinkConfiguration: Sendable {
    public var opus: OpusConfiguration
    /// When `false` (default), the capture audio gate opens automatically once all boundary checks
    /// pass and closes immediately on uncertainty or mismatch. When `true`, opening the gate
    /// Requires BOTH positive boundary verification AND an explicit `setGate(true)` call from the state machine.
    public var requireExplicitGate: Bool
    /// Enables wire-protocol test-build `ping`/`pong` control messages.
    public var allowTestControlMessages: Bool
    /// Maximum time to wait for full non-trickle ICE gathering to complete.
    public var gatherTimeoutSeconds: TimeInterval
    /// Periodic stats polling interval in milliseconds (0 disables background polling).
    public var statsPollIntervalMs: Int
    /// Verifies that `boundary.localAddress` currently belongs to `boundary.localInterfaceIndex`.
    public var interfaceChecker: any BoundaryInterfaceChecking
    /// Optional observer invoked once per link when the negotiated codec is read back from stats.
    public var onNegotiatedCodecLogged: (@Sendable (NegotiatedAudioCodec) -> Void)?
    /// Upper bound (ns) for control-side quiescence of already-admitted capture deliveries during revocation.
    public var revocationQuiesceTimeoutNs: UInt64 = LinkAudioAuthorization.defaultRevocationQuiesceTimeoutNs
    /// Optional reporter invoked if a revocation's bounded quiesce wait exceeds `revocationQuiesceTimeoutNs`.
    public var onRevocationQuiesceTimeout: (@Sendable (RevocationQuiesceResult) -> Void)?
    /// Internal monotonic nanosecond clock (injectable for deterministic tests; never wall-clock).
    internal var monotonicClockNs: @Sendable () -> UInt64 = LinkAudioAuthorization.defaultMonotonicClockNs
    /// Monotonic statistics cache lifetime required after revocation before a new collection can count.
    internal var statsCacheLifetimeNs: UInt64 = LinkAudioAuthorization.defaultStatsCacheLifetimeNs
    /// Per-request monotonic watchdog bound for native `pc.statistics` completion.
    /// Default 2,000 ms (2 s): in-memory native collection takes < 5 ms under ordinary load (even heavy
    /// scheduling spikes stay well below 2 s), while fitting inside sender verify (3 s) and recovery (5 s) budgets.
    internal var statsRequestTimeoutNs: UInt64 = RTCLink.defaultStatsRequestTimeoutNs
    /// Optional override for freshness-retry timer delay in deterministic fake-clock tests (ms).
    internal var testingFreshnessRetryDelayMs: Int? = nil
    /// Optional injectable statistics provider for deterministic tests (nil uses real `pc.statistics`).
    internal var testingStatsProvider: (@Sendable () -> RTCStatisticsSnapshot?)? = nil
    /// Optional controllable native statistics requester for deterministic tests (nil uses `testingStatsProvider` or real `pc.statistics`).
    internal var testingNativeStatsRequester: (@Sendable (UInt64, @escaping @Sendable (RTCStatisticsSnapshot?) -> Void) -> Void)? = nil
    /// Internal peer/WebRTC tuning options (defaults to production settings).
    internal var peerTuning: RTCFactoryConfig.PeerTuningOptions = .production
    /// When `true` (default), receiver Answer sets `a=setup:passive`
    /// (whenever the remote Offer specifies `a=setup:actpass`) so the sender (iPad) acts as DTLS
    /// client and starts DTLS on its first STUN Binding Request.
    internal var receiverPassiveDTLSRole: Bool = true
    /// When `true`, if the statistics collection triggered
    /// by `didReceiveFirstPacketFor(.audio)` observes zero packets, schedules one fresh collection
    /// right after WebRTC's statistics cache lifetime rather than waiting for the 250 ms poll.
    internal var retryFirstAudioPacketAfterCacheLifetime: Bool = true
    /// Internal test-only switch reproducing pre-fix `LKRTCRtpReceiver` `isEqual` deduplication
    /// strictly for the alternating before/after benchmark (`true` in production).
    internal var retainReceiverWrappersByIdentity: Bool = true

    public static var defaultAllowTestControlMessages: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    public init(
        opus: OpusConfiguration = .production,
        requireExplicitGate: Bool = false,
        allowTestControlMessages: Bool = RTCLinkConfiguration.defaultAllowTestControlMessages,
        gatherTimeoutSeconds: TimeInterval = 5.0,
        statsPollIntervalMs: Int = 250,
        interfaceChecker: any BoundaryInterfaceChecking = SystemBoundaryInterfaceChecker(),
        onNegotiatedCodecLogged: (@Sendable (NegotiatedAudioCodec) -> Void)? = nil
    ) {
        self.opus = opus
        self.requireExplicitGate = requireExplicitGate
        self.allowTestControlMessages = allowTestControlMessages
        self.gatherTimeoutSeconds = max(0.5, gatherTimeoutSeconds)
        self.statsPollIntervalMs = max(0, statsPollIntervalMs)
        self.interfaceChecker = interfaceChecker
        self.onNegotiatedCodecLogged = onNegotiatedCodecLogged
    }
}

/// Result of full-gather local SDP preparation (Offer or Answer).
public struct PreparedSDP: Equatable, Sendable {
    public let validated: ValidatedSDP
    public let gatherDurationMs: Double

    public var sdpData: Data { validated.utf8Data }
    public var byteCount: Int { validated.byteCount }
    public var sha256Fingerprint: String { validated.sha256Fingerprint }

    public init(validated: ValidatedSDP, gatherDurationMs: Double) {
        self.validated = validated
        self.gatherDurationMs = gatherDurationMs
    }
}

/// Weak delegate proxy invalidated atomically at the start of `RTCLink.close()`.
/// Prevents late WebRTC callbacks on signaling/worker threads from touching a closing or deallocated link.
private final class RTCLinkDelegateProxy: NSObject,
    LKRTCPeerConnectionDelegate,
    LKRTCDataChannelDelegate,
    LKRTCRtpReceiverDelegate,
    @unchecked Sendable
{
    private let invalidated = RTAtomicInt32(0)
    private let ownerLock: OSAllocatedUnfairLock<WeakOwnerBox>

    private struct WeakOwnerBox {
        weak var owner: RTCLink?
    }

    init(owner: RTCLink) {
        self.ownerLock = OSAllocatedUnfairLock(initialState: WeakOwnerBox(owner: owner))
        super.init()
    }

    var isInvalidated: Bool {
        invalidated.load() != 0
    }

    func invalidate() {
        invalidated.store(1)
        ownerLock.withLock { $0.owner = nil }
    }

    func activeOwner() -> RTCLink? {
        guard invalidated.load() == 0 else { return nil }
        return ownerLock.withLock { $0.owner }
    }

    // MARK: - LKRTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {
        // Signaling state tracked via explicit async operation completions.
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {
        activeOwner()?.enqueueIceConnectionStateChange(newState)
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChangeStandardizedIceConnectionState newState: LKRTCIceConnectionState) {
        activeOwner()?.enqueueIceConnectionStateChange(newState)
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        activeOwner()?.enqueuePeerConnectionStateChange(newState)
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {
        activeOwner()?.enqueueIceGatheringStateChange(newState)
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        // Full non-trickle gathering collects all candidates from `localDescription` upon `.complete`.
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {
        activeOwner()?.handleIncomingDataChannelOnSignalingThread(dataChannel)
    }

    func peerConnection(
        _ peerConnection: LKRTCPeerConnection,
        didChangeLocalCandidate local: LKRTCIceCandidate,
        remoteCandidate remote: LKRTCIceCandidate,
        lastReceivedMs lastDataReceivedMs: Int32,
        changeReason reason: String
    ) {
        activeOwner()?.enqueueSelectedCandidatePairChange(localSDP: local.sdp, remoteSDP: remote.sdp)
    }

    func peerConnection(
        _ peerConnection: LKRTCPeerConnection,
        didAdd rtpReceiver: LKRTCRtpReceiver,
        streams mediaStreams: [LKRTCMediaStream]
    ) {
        activeOwner()?.attachReceiverDelegateOnSignalingThread(rtpReceiver)
    }

    // MARK: - LKRTCDataChannelDelegate

    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        activeOwner()?.enqueueDataChannelStateChange(dataChannel.readyState, from: dataChannel)
    }

    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        activeOwner()?.enqueueDataChannelMessage(data: buffer.data, isBinary: buffer.isBinary, from: dataChannel)
    }

    // MARK: - LKRTCRtpReceiverDelegate

    func rtpReceiver(_ rtpReceiver: LKRTCRtpReceiver, didReceiveFirstPacketFor mediaType: LKRTCRtpMediaType) {
        if mediaType == .audio {
            activeOwner()?.enqueueFirstAudioPacketReceived()
        }
    }

    func rtpReceiver(
        _ rtpReceiver: LKRTCRtpReceiver,
        didReceiveFirstPacketForMediaTypeAfterReceptiveChange mediaType: LKRTCRtpMediaType
    ) {
        if mediaType == .audio {
            activeOwner()?.enqueueFirstAudioPacketReceived()
        }
    }
}

/// One isolated WebRTC link (either sender or receiver) owning its own `LKRTCPeerConnectionFactory`,
/// its own custom `LKRTCAudioDevice`, its own fresh ECDSA certificate, its own `ctl` data channel,
/// strict boundary verification and fail-closed audio gate, and race-free teardown.
public final class RTCLink: @unchecked Sendable {
    private static let logger = Logger(subsystem: "do.claude.skymic.rtc", category: "RTCLink")

    /// Default per-request monotonic watchdog bound for a native statistics collection (2,000 ms).
    internal static let defaultStatsRequestTimeoutNs: UInt64 = 2_000_000_000

    public let id: UUID
    public let role: RTCLinkRole
    public let boundary: LinkBoundary
    public let configuration: RTCLinkConfiguration

    public let captureAdapter: CaptureDeviceAdapter?
    public let playoutAdapter: PlayoutDeviceAdapter?
    /// Single authorization object per link owning the verdict "this link may carry audio".
    public let authorization: LinkAudioAuthorization
    internal let gate: CaptureAudioGate

    private let workQueue: DispatchQueue
    private let workQueueKey = DispatchSpecificKey<UInt8>()
    private let eventQueue: DispatchQueue
    private let eventQueueKey = DispatchSpecificKey<UInt8>()
    private let teardownQueue: DispatchQueue
    private let teardownQueueKey = DispatchSpecificKey<UInt8>()

    private struct CloseCoordinator {
        var phase: RTCLinkCloseState = .open
        var completionGroup: DispatchGroup?
    }

    private let closeStateAtomic = RTAtomicInt32(RTCLinkCloseState.open.rawValue)
    /// Set synchronously on explicit local `close(...)`, `deinit`, or local/protocol fail-close
    /// so queued `.channelOpen`/`.control(...)` events are suppressed immediately, while remaining
    /// `0` during remote terminal closure so already-accepted controls deliver FIFO before `.closed`.
    private let suppressQueuedControlEventsAtomic = RTAtomicInt32(0)
    private let closeLock = OSAllocatedUnfairLock<CloseCoordinator>(initialState: CloseCoordinator())
    private let gatherOpCounter = RTAtomicInt64(0)
    private let remoteDescOpCounter = RTAtomicInt64(0)
    private let gatherCancellationWinCounter = RTAtomicInt32(0)
    private let remoteDescriptionCancellationWinCounter = RTAtomicInt32(0)

    /// Optional testing hook run inside `performTeardown` while in `.closing` state (after audio
    /// revocation and before completion) to deterministically test concurrent `close()` callers.
    internal var testingHookDuringTeardownBeforeFinish: (@Sendable () -> Void)?
    /// Optional testing hook invoked when a negotiation phase is actually entered.
    internal var testingHookOnPhaseEntered: (@Sendable (TestingNegotiationPhase) -> Void)?
    /// Optional internal milestone timestamp hook strictly for test-target benchmarks.
    internal var testingOnMilestone: (@Sendable (RTCLinkMilestone, UInt64) -> Void)?
    /// Optional testing hook executed inside `recheckBoundary()` right after synchronous revocation
    /// and BEFORE enqueueing `workQueue.async`.
    internal var testingHookBeforeEnqueueRecheckWork: (@Sendable () -> Void)?
    /// Optional controllable native `setRemoteDescription` operation for deterministic teardown tests
    /// allows holding the native completion truly outstanding, cancelling, and
    /// then releasing the late completion to prove exactly one cancellation and zero subsequent success.
    internal var testingSetRemoteDescriptionOperation: (@Sendable (
        LKRTCSdpType,
        String,
        @escaping @Sendable ((any Error)?) -> Void
    ) -> Void)?
    /// Optional testing hook invoked synchronously right after `channel.delegate = proxy` and before
    /// reading `channel.readyState` during control-channel delegate registration.
    internal var testingOnControlChannelDelegateInstalled: (@Sendable (LKRTCDataChannel, any LKRTCDataChannelDelegate) -> Void)?
    /// Optional testing override for `channel.readyState` read immediately after delegate installation.
    internal var testingInitialControlChannelStateOverride: LKRTCDataChannelState?

    private enum NegotiationPhase: Equatable {
        case idle
        case preparingOffer
        case offerPrepared
        case applyingAnswer
        case answering
        case negotiated
        case failed
    }

    private struct GatherWaiter: @unchecked Sendable {
        let operationID: UInt64
        let startUptimeNs: UInt64
        var timeoutTimer: DispatchSourceTimer?
        var completed: Bool = false
        let onComplete: @Sendable (Result<Double, SignalFailure>) -> Void
    }

    private struct RemoteDescriptionWaiter: @unchecked Sendable {
        let operationID: UInt64
        var completed: Bool = false
        let onComplete: @Sendable (Result<Void, SignalFailure>) -> Void
    }

    private struct PendingFetchWaiter: @unchecked Sendable {
        let epoch: UInt64
        let finish: @Sendable (RTCStatisticsSnapshot?) -> Void
    }

    private struct InFlightStatisticsRequest: @unchecked Sendable {
        let requestID: UInt64
        let collection: StatisticsCollectionToken
        let includesVerification: Bool
        let forFirstAudioFollowUp: Bool
        var dead: Bool = false
        var watchdogTimer: DispatchSourceTimer?
        var fetchWaiters: [PendingFetchWaiter] = []
    }

    private struct AuthorizedPairKey: Equatable, Sendable {
        let localAddress: String
        let localPort: UInt16
        let remoteAddress: String
        let remotePort: UInt16
        let localProtocol: String
        let remoteProtocol: String

        init(_ pair: SelectedCandidatePairSnapshot) {
            self.localAddress = pair.localAddress
            self.localPort = pair.localPort
            self.remoteAddress = pair.remoteAddress
            self.remotePort = pair.remotePort
            self.localProtocol = pair.localProtocol
            self.remoteProtocol = pair.remoteProtocol
        }
    }

    private struct State: @unchecked Sendable {
        var factory: LKRTCPeerConnectionFactory?
        var peerConnection: LKRTCPeerConnection?
        var audioTrack: LKRTCAudioTrack?
        var dataChannel: LKRTCDataChannel?
        var receiversWithDelegate: [LKRTCRtpReceiver] = []
        var proxy: RTCLinkDelegateProxy?

        var onEvent: (@Sendable (LinkEvent) -> Void)?
        var closing: Bool = false
        var closed: Bool = false
        var closedEventEmitted: Bool = false
        var negotiationPhase: NegotiationPhase = .idle

        var localValidatedSDP: ValidatedSDP?
        var remoteValidatedSDP: ValidatedSDP?
        var hasAppliedAnswer: Bool = false

        var iceGatheringState: LKRTCIceGatheringState = .new
        var iceConnected: Bool = false
        var iceCompleted: Bool = false
        var dtlsConnected: Bool = false
        var peerConnectionConnected: Bool = false

        var observedPairFromDelegate: SelectedCandidatePairSnapshot?
        var observedPairFromStats: SelectedCandidatePairSnapshot?
        var lastAuthorizedPair: (epoch: UInt64, key: AuthorizedPairKey)?
        var statsDTLSConnected: Bool = false
        var statsRemoteFingerprint: String?

        var boundaryViolationCount: Int = 0

        var controlChannelAccepted: Bool = false
        var controlChannelOpenPublished: Bool = false
        var controlChannelOpen: Bool = false
        var lastSeenControlSeq: UInt64 = 0
        var lastReportedRxPackets: UInt64 = 0
        var lastGatherDurationMs: Double?
        var lastLocalSDPByteCount: Int?
        var lastRemoteSDPByteCount: Int?
        var lastStatistics: RTCStatisticsSnapshot?
        var mediaRateBaseline: RTCStatisticsSnapshot?
        var lastNegotiatedCodec: NegotiatedAudioCodec?
        var loggedNegotiatedCodec: Bool = false

        var gatherWaiter: GatherWaiter?
        var remoteDescriptionWaiter: RemoteDescriptionWaiter?
        var statsTimer: DispatchSourceTimer?
        var freshnessRetryTimer: DispatchSourceTimer?
        var firstAudioPacketRetryTimer: DispatchSourceTimer?
        var firstAudioPacketCallbackMonotonicNs: UInt64?
        var firstAudioPacketFollowUpPending: Bool = false
        var firstAudioPacketRetryUsed: Bool = false
        var lastStatsReportTimestampUs: Double?
        var lastFreshStatsReportMonotonicNs: UInt64?
        // Single per-peer statistics collector state: at most one native request at a time.
        var inFlightStatsRequest: InFlightStatisticsRequest?
        var verificationPending: Bool = false
        var pollPending: Bool = false
        var pendingFetchWaiters: [PendingFetchWaiter] = []
        var nextStatsRequestID: UInt64 = 0
        var activeNativeStatsRequests: Int = 0
        var maxConcurrentNativeStatsRequests: Int = 0
        var discardedDeadStatsCount: Int = 0
        var statsWatchdogTimeoutCount: Int = 0
        var publishedSelectedReady: Bool = false
        var publishedReadinessEpoch: UInt64 = 0
        var supersededInvalidationDropCount: Int = 0
        var statisticsQueryCount: Int = 0
        var staleCacheRejectCount: Int = 0
        var staleEpochDiscardCount: Int = 0
    }

    private let stateLock: OSAllocatedUnfairLock<State>

    /// Optional testing hook invoked on receiver inside `acceptOfferAndPrepareAnswer` after local
    /// Answer gathering/filtering succeeds and BEFORE `localValidatedSDP` & `hasAppliedAnswer` are committed.
    internal var testingHookBeforeAnswerReadyCommit: (@Sendable (PreparedSDP) async -> Void)?

    // MARK: - Factory constructors

    /// Creates an isolated sender link backed by one consumer slot of `fanOut`.
    /// Starts with its audio gate CLOSED until boundary verification succeeds.
    public static func makeSender(
        id: UUID = UUID(),
        boundary: LinkBoundary,
        fanOut: CaptureFanOut,
        configuration: RTCLinkConfiguration = RTCLinkConfiguration()
    ) throws -> RTCLink {
        guard IPv4Address.isCanonical(boundary.localAddress),
              IPv4Address.isCanonical(boundary.remoteAddress) else {
            throw SignalFailure.boundaryViolation
        }
        guard let adapter = fanOut.makeAdapter() else {
            throw SignalFailure.busy
        }
        adapter.setGate(false)
        do {
            return try RTCLink(
                id: id,
                role: .sender,
                boundary: boundary,
                configuration: configuration,
                captureAdapter: adapter,
                playoutAdapter: nil
            )
        } catch {
            adapter.detach()
            throw error
        }
    }

    /// Creates an isolated receiver link backed by an isolated `PlayoutDeviceAdapter` registered on `playoutRouter`.
    public static func makeReceiver(
        id: UUID = UUID(),
        boundary: LinkBoundary,
        playoutRouter: PlayoutRouter,
        configuration: RTCLinkConfiguration = RTCLinkConfiguration()
    ) throws -> RTCLink {
        guard IPv4Address.isCanonical(boundary.localAddress),
              IPv4Address.isCanonical(boundary.remoteAddress) else {
            throw SignalFailure.boundaryViolation
        }
        let adapter = playoutRouter.makeAdapter()
        do {
            return try RTCLink(
                id: id,
                role: .receiver,
                boundary: boundary,
                configuration: configuration,
                captureAdapter: nil,
                playoutAdapter: adapter
            )
        } catch {
            adapter.detach()
            throw error
        }
    }

    /// Internal test-only sender factory skipping native WebRTC thread/PeerConnection creation so
    /// 20,000-interleaving stress tests exercise 100% of real `RTCLink`, `LinkAudioAuthorization`,
    /// `CaptureFanOut`, `CaptureDeviceAdapter`, and `close()` concurrency paths rapidly and TSan-cleanly.
    internal static func makeSenderWithoutPeerConnectionForTesting(
        id: UUID = UUID(),
        boundary: LinkBoundary,
        fanOut: CaptureFanOut,
        configuration: RTCLinkConfiguration = RTCLinkConfiguration()
    ) throws -> RTCLink {
        guard IPv4Address.isCanonical(boundary.localAddress),
              IPv4Address.isCanonical(boundary.remoteAddress) else {
            throw SignalFailure.boundaryViolation
        }
        guard let adapter = fanOut.makeAdapter() else {
            throw SignalFailure.busy
        }
        do {
            return try RTCLink(
                id: id,
                role: .sender,
                boundary: boundary,
                configuration: configuration,
                captureAdapter: adapter,
                playoutAdapter: nil,
                skipNativePeerConnection: true
            )
        } catch {
            adapter.detach()
            throw error
        }
    }

    internal static func makeReceiverWithoutPeerConnectionForTesting(
        id: UUID = UUID(),
        boundary: LinkBoundary,
        playoutRouter: PlayoutRouter,
        configuration: RTCLinkConfiguration = RTCLinkConfiguration()
    ) throws -> RTCLink {
        guard IPv4Address.isCanonical(boundary.localAddress),
              IPv4Address.isCanonical(boundary.remoteAddress) else {
            throw SignalFailure.boundaryViolation
        }
        let adapter = playoutRouter.makeAdapter()
        do {
            return try RTCLink(
                id: id,
                role: .receiver,
                boundary: boundary,
                configuration: configuration,
                captureAdapter: nil,
                playoutAdapter: adapter,
                skipNativePeerConnection: true
            )
        } catch {
            adapter.detach()
            throw error
        }
    }

    private init(
        id: UUID,
        role: RTCLinkRole,
        boundary: LinkBoundary,
        configuration: RTCLinkConfiguration,
        captureAdapter: CaptureDeviceAdapter?,
        playoutAdapter: PlayoutDeviceAdapter?,
        skipNativePeerConnection: Bool = false
    ) throws {
        self.id = id
        self.role = role
        self.boundary = boundary
        self.configuration = configuration
        self.captureAdapter = captureAdapter
        self.playoutAdapter = playoutAdapter
        self.authorization = LinkAudioAuthorization(
            externalGateEnabled: !configuration.requireExplicitGate,
            statsCacheLifetimeNs: configuration.statsCacheLifetimeNs,
            quiesceTimeoutNs: configuration.revocationQuiesceTimeoutNs,
            onQuiesceTimeout: configuration.onRevocationQuiesceTimeout,
            monotonicClockNs: configuration.monotonicClockNs
        )
        self.gate = captureAdapter?.gate ?? CaptureAudioGate(
            label: "MicLinkRTC.Link.\(id.uuidString).gate",
            requiresBoundaryVerification: false,
            externalGateEnabled: !configuration.requireExplicitGate
        )
        self.workQueue = DispatchQueue(label: "MicLinkRTC.Link.\(id.uuidString).work")
        self.workQueue.setSpecific(key: workQueueKey, value: 1)
        self.eventQueue = DispatchQueue(label: "MicLinkRTC.Link.\(id.uuidString).events")
        self.eventQueue.setSpecific(key: eventQueueKey, value: 1)
        self.teardownQueue = DispatchQueue(label: "MicLinkRTC.Link.\(id.uuidString).teardown")
        self.teardownQueue.setSpecific(key: teardownQueueKey, value: 1)

        let audioDevice: any LKRTCAudioDevice
        if let captureAdapter {
            audioDevice = captureAdapter
        } else if let playoutAdapter {
            // Bind the receiver link's LinkAudioAuthorization BEFORE creating WebRTC's factory/ADM
            // so even an early route can never emit non-zero unverified audio.
            playoutAdapter.bindLinkAuthorization(authorization)
            audioDevice = playoutAdapter
        } else {
            throw SignalFailure.internalError
        }

        self.stateLock = OSAllocatedUnfairLock(initialState: State())

        if skipNativePeerConnection {
            stateLock.withLock { state in
                state.controlChannelAccepted = (role == .sender)
            }
            if let captureAdapter {
                captureAdapter.bindLinkAuthorization(authorization) { [weak self] open in
                    self?.setGate(open)
                }
            }
            return
        }

        let factory = RTCFactoryConfig.makeFactory(
            audioDevice: audioDevice,
            fieldTrials: configuration.peerTuning.fieldTrials
        )
        let peerConfig = try RTCFactoryConfig.makePeerConfiguration(
            opus: configuration.opus,
            tuning: configuration.peerTuning
        )

        let proxy = RTCLinkDelegateProxy(owner: self)
        guard let pc = factory.peerConnection(
            with: peerConfig,
            constraints: RTCFactoryConfig.makeEmptyConstraints(),
            delegate: proxy
        ) else {
            proxy.invalidate()
            throw SignalFailure.internalError
        }

        var localTrack: LKRTCAudioTrack?
        var localChannel: LKRTCDataChannel?

        if role == .sender {
            let source = factory.audioSource(with: RTCFactoryConfig.makeRawAudioSourceConstraints())
            let track = factory.audioTrack(with: source, trackId: "mic-\(id.uuidString)")
            _ = track.setAudioProcessingOptions(.raw())

            let transceiverInit = LKRTCRtpTransceiverInit()
            transceiverInit.direction = .sendOnly
            transceiverInit.streamIds = ["miclink"]

            guard let transceiver = pc.addTransceiver(with: track, init: transceiverInit) else {
                pc.delegate = nil
                pc.close()
                proxy.invalidate()
                throw SignalFailure.internalError
            }

            Self.applyOpusOnlyCodecPreferences(
                factory: factory,
                transceiver: transceiver,
                isSender: true
            )
            Self.configureSenderEncodingParameters(
                sender: transceiver.sender,
                opus: configuration.opus
            )

            let dcConfig = RTCFactoryConfig.makeControlChannelConfiguration()
            guard let dc = pc.dataChannel(forLabel: "ctl", configuration: dcConfig) else {
                pc.delegate = nil
                pc.close()
                proxy.invalidate()
                throw SignalFailure.internalError
            }
            localTrack = track
            localChannel = dc
        }

        let finalTrack = localTrack
        let finalChannel = localChannel
        stateLock.withLockUnchecked { state in
            state.factory = factory
            state.peerConnection = pc
            state.audioTrack = finalTrack
            state.dataChannel = finalChannel
            state.controlChannelAccepted = (finalChannel != nil)
            state.proxy = proxy
        }

        // Bind the link's single LinkAudioAuthorization onto the sender capture adapter BEFORE
        // opening any channels so the real-time audio callback reads authorization directly.
        if let captureAdapter {
            captureAdapter.bindLinkAuthorization(authorization) { [weak self] open in
                self?.setGate(open)
            }
        }

        // Register data channel delegate OFF all locks per RTCDataChannel.h requirements.
        if let localChannel {
            installControlChannelDelegate(localChannel, proxy: proxy)
        }
    }

    deinit {
        close(reason: .cancelled, emitEvent: false, fromDeinit: true)
    }

    // MARK: - Public observable properties

    public var onEvent: (@Sendable (LinkEvent) -> Void)? {
        get { stateLock.withLock { $0.onEvent } }
        set { stateLock.withLock { $0.onEvent = newValue } }
    }

    /// Current close lifecycle state (`.open`, `.closing`, `.closed`).
    public var closeState: RTCLinkCloseState {
        RTCLinkCloseState(rawValue: closeStateAtomic.load()) ?? .closed
    }

    /// True ONLY after teardown has completely finished (callbacks quiet and resources disposed).
    public var isClosed: Bool { closeStateAtomic.load() == RTCLinkCloseState.closed.rawValue }

    /// Internal fast check that returns true as soon as teardown starts (`.closing` or `.closed`).
    internal var isClosingOrClosed: Bool { closeStateAtomic.load() != RTCLinkCloseState.open.rawValue }
    public var isBoundaryVerified: Bool { authorization.isBoundaryVerified }
    public var isAudioGateOpen: Bool {
        guard authorization.isOpen else { return false }
        if let captureAdapter {
            return captureAdapter.isGateOpen
        }
        return true
    }
    public var isControlChannelOpen: Bool { stateLock.withLock { $0.controlChannelOpen } }
    public var boundaryViolationCount: Int { stateLock.withLock { $0.boundaryViolationCount } }
    public var lastGatherDurationMs: Double? { stateLock.withLock { $0.lastGatherDurationMs } }
    public var lastLocalSDPByteCount: Int? { stateLock.withLock { $0.lastLocalSDPByteCount } }
    public var lastRemoteSDPByteCount: Int? { stateLock.withLock { $0.lastRemoteSDPByteCount } }
    public var lastNegotiatedCodec: NegotiatedAudioCodec? { stateLock.withLock { $0.lastNegotiatedCodec } }
    public var lastStatistics: RTCStatisticsSnapshot? { stateLock.withLock { $0.lastStatistics } }
    public var receivedAudioPackets: UInt64 { stateLock.withLock { $0.lastReportedRxPackets } }
    public var revocationQuiesceTimeoutCount: Int64 { authorization.quiesceTimeoutCount }

    // MARK: - Sender negotiation

    /// Creates an Offer, gathers fully (no trickle), filters to `boundary.localAddress`,
    /// aligns default destinations, tunes Opus, and returns the verified Offer SDP with metrics.
    /// Enforces one-negotiation-per-link by reserving `.preparingOffer` atomically before suspension.
    public func prepareOffer() async -> Result<PreparedSDP, SignalFailure> {
        let reserved: Result<LKRTCPeerConnection, SignalFailure> = stateLock.withLockUnchecked { state in
            guard role == .sender else { return .failure(.internalError) }
            guard !state.closing, !state.closed, let pc = state.peerConnection else { return .failure(.cancelled) }
            guard state.negotiationPhase == .idle else { return .failure(.busy) }
            state.negotiationPhase = .preparingOffer
            return .success(pc)
        }
        let pc: LKRTCPeerConnection
        switch reserved {
        case .success(let value):
            pc = value
        case .failure(let failure):
            return .failure(failure)
        }

        func failPrepare(_ failure: SignalFailure, emitFailure: Bool = true) -> Result<PreparedSDP, SignalFailure> {
            stateLock.withLock { state in
                if state.negotiationPhase == .preparingOffer {
                    state.negotiationPhase = .failed
                }
            }
            if emitFailure {
                emit(.prepared(.failure(failure)))
            }
            return .failure(failure)
        }

        // 1. Create raw Offer.
        let offerResult = await createOffer(on: pc)
        guard case .success(let rawOffer) = offerResult else {
            if case .failure(let f) = offerResult {
                return failPrepare(f)
            }
            return failPrepare(.internalError)
        }
        guard !isClosingOrClosed else { return failPrepare(.cancelled, emitFailure: false) }

        // 2. Tune Opus in local offer prior to setLocalDescription.
        let tunedOfferSDP: String
        do {
            tunedOfferSDP = try SDPProcessor.tuneOpusInLocalSDP(rawOffer, opus: configuration.opus)
        } catch let err as SDPError {
            return failPrepare(err.signalFailure)
        } catch {
            return failPrepare(.internalError)
        }

        // 3. Apply local description and wait for full ICE gathering.
        let gatherResult = await setLocalDescriptionAndGatherFully(
            pc: pc,
            description: LKRTCSessionDescription(type: .offer, sdp: tunedOfferSDP)
        )
        guard case .success(let gatherDurationMs) = gatherResult else {
            if case .failure(let f) = gatherResult {
                return failPrepare(f)
            }
            return failPrepare(.internalError)
        }
        guard !isClosingOrClosed else { return failPrepare(.cancelled, emitFailure: false) }

        // 4. Filter gathered local SDP strictly to boundary.localAddress.
        guard let gatheredSDP = pc.localDescription?.sdp else {
            return failPrepare(.internalError)
        }

        do {
            let validated = try SDPProcessor.filterLocalSDP(
                gatheredSDP,
                role: .offer,
                expectedLocalAddress: boundary.localAddress,
                opus: configuration.opus
            )
            let prepared = PreparedSDP(validated: validated, gatherDurationMs: gatherDurationMs)
            stateLock.withLock { state in
                state.localValidatedSDP = validated
                state.lastGatherDurationMs = gatherDurationMs
                state.lastLocalSDPByteCount = validated.byteCount
                if state.negotiationPhase == .preparingOffer {
                    state.negotiationPhase = .offerPrepared
                }
            }
            emit(.prepared(.success(validated.utf8Data)))
            return .success(prepared)
        } catch let err as SDPError {
            return failPrepare(err.signalFailure)
        } catch {
            return failPrepare(.internalError)
        }
    }

    /// Validates an authenticated remote Answer against `boundary.remoteAddress` BEFORE
    /// applying it via `setRemoteDescription`, then triggers boundary/transport verification.
    /// Atomically reserves `.applyingAnswer` (requiring `.offerPrepared`) before suspension.
    public func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure> {
        let reserved: Result<LKRTCPeerConnection, SignalFailure> = stateLock.withLockUnchecked { state in
            guard role == .sender else { return .failure(.internalError) }
            guard !state.closing, !state.closed, let pc = state.peerConnection else { return .failure(.cancelled) }
            guard state.negotiationPhase == .offerPrepared else { return .failure(.busy) }
            state.negotiationPhase = .applyingAnswer
            return .success(pc)
        }
        let pc: LKRTCPeerConnection
        switch reserved {
        case .success(let value):
            pc = value
        case .failure(let failure):
            return .failure(failure)
        }

        func failApply(_ failure: SignalFailure, emitFailure: Bool = true) -> Result<Void, SignalFailure> {
            stateLock.withLock { state in
                if state.negotiationPhase == .applyingAnswer {
                    state.negotiationPhase = .failed
                }
            }
            if emitFailure {
                emit(.applied(.failure(failure)))
            }
            return .failure(failure)
        }

        // 1. Strict boundary validation BEFORE passing SDP to WebRTC.
        let validatedRemote: ValidatedSDP
        do {
            validatedRemote = try SDPProcessor.validateRemoteSDP(
                answerData,
                expectedRole: .answer,
                expectedRemoteAddress: boundary.remoteAddress
            )
        } catch let err as SDPError {
            let failure = err.signalFailure
            if failure == .boundaryViolation {
                recordBoundaryViolationAndClose()
            }
            return failApply(failure)
        } catch {
            return failApply(.malformed)
        }

        guard !isClosingOrClosed else { return failApply(.cancelled, emitFailure: false) }

        stateLock.withLock { state in
            state.remoteValidatedSDP = validatedRemote
            state.lastRemoteSDPByteCount = validatedRemote.byteCount
        }

        // 2. Apply validated remote Answer.
        let remoteDesc = LKRTCSessionDescription(type: .answer, sdp: validatedRemote.sdp)
        let setResult = await setRemoteDescription(on: pc, description: remoteDesc)
        guard case .success = setResult else {
            if case .failure(let f) = setResult {
                return failApply(f)
            }
            return failApply(.internalError)
        }
        guard !isClosingOrClosed else { return failApply(.cancelled, emitFailure: false) }

        stateLock.withLock { state in
            state.hasAppliedAnswer = true
            if state.negotiationPhase == .applyingAnswer {
                state.negotiationPhase = .negotiated
            }
        }
        let answerAppliedNs = DispatchTime.now().uptimeNanoseconds
        testingOnMilestone?(.remoteDescriptionSet, answerAppliedNs)
        testingOnMilestone?(.answerApplied, answerAppliedNs)
        emit(.applied(.success(())))
        // Only query stats once DTLS/PeerConnection connects so WebRTC's stats collector caches both
        // local and remote certificates; if already connected, schedule verification now.
        if stateLock.withLock({ $0.peerConnectionConnected }) {
            startStatsPollingIfNeeded()
            scheduleBoundaryVerification()
        }
        return .success(())
    }

    // MARK: - Receiver negotiation

    /// Validates an authenticated remote Offer against `boundary.remoteAddress` BEFORE
    /// applying it, configures the receiver transceiver as `.recvOnly` with Opus preference,
    /// creates & gathers the Answer fully (no trickle), and filters it to `boundary.localAddress`.
    /// Atomically reserves `.answering` (requiring `.idle`) before suspension.
    public func acceptOfferAndPrepareAnswer(_ offerData: Data) async -> Result<PreparedSDP, SignalFailure> {
        let reserved: Result<(LKRTCPeerConnection, LKRTCPeerConnectionFactory), SignalFailure> = stateLock.withLockUnchecked { state in
            guard role == .receiver else { return .failure(.internalError) }
            guard !state.closing, !state.closed, let pc = state.peerConnection, let factory = state.factory else {
                return .failure(.cancelled)
            }
            guard state.negotiationPhase == .idle else { return .failure(.busy) }
            state.negotiationPhase = .answering
            return .success((pc, factory))
        }
        let pc: LKRTCPeerConnection
        let factory: LKRTCPeerConnectionFactory
        switch reserved {
        case .success(let pair):
            pc = pair.0
            factory = pair.1
        case .failure(let failure):
            return .failure(failure)
        }

        func failAnswer(_ failure: SignalFailure) -> Result<PreparedSDP, SignalFailure> {
            stateLock.withLock { state in
                if state.negotiationPhase == .answering {
                    state.negotiationPhase = .failed
                }
            }
            return .failure(failure)
        }

        // 1. Strict boundary validation BEFORE passing SDP to WebRTC.
        let validatedRemote: ValidatedSDP
        do {
            validatedRemote = try SDPProcessor.validateRemoteSDP(
                offerData,
                expectedRole: .offer,
                expectedRemoteAddress: boundary.remoteAddress
            )
        } catch let err as SDPError {
            let failure = err.signalFailure
            if failure == .boundaryViolation {
                recordBoundaryViolationAndClose()
            }
            return failAnswer(failure)
        } catch {
            return failAnswer(.malformed)
        }

        guard !isClosingOrClosed else { return failAnswer(.cancelled) }

        stateLock.withLock { state in
            state.remoteValidatedSDP = validatedRemote
            state.lastRemoteSDPByteCount = validatedRemote.byteCount
        }

        // 2. Apply validated remote Offer with candidates stripped and default destinations
        //    neutralised so un-maskable macOS sockets (en0) have no remote
        //    endpoint to ping; the receiver learns the sender as prflx on the Tailscale socket that
        //    receives the sender's STUN check.
        let trickleOfferSDP: String
        do {
            trickleOfferSDP = try SDPProcessor.stripRemoteCandidatesForTrickle(validatedRemote)
        } catch let err as SDPError {
            return failAnswer(err.signalFailure)
        } catch {
            return failAnswer(.internalError)
        }
        let offerDesc = LKRTCSessionDescription(type: .offer, sdp: trickleOfferSDP)
        let setRemoteResult = await setRemoteDescription(on: pc, description: offerDesc)
        guard case .success = setRemoteResult else {
            if case .failure(let f) = setRemoteResult { return failAnswer(f) }
            return failAnswer(.internalError)
        }
        guard !isClosingOrClosed else { return failAnswer(.cancelled) }

        // 3. Ensure receiver audio transceiver is strictly recvOnly and prefers Opus without RED.
        // Note: `pc.transceivers` constructs fresh `LKRTCRtpReceiver` wrappers whose `init` calls
        // `nativeRtpReceiver->SetObserver(_observer)` and whose `dealloc` calls `SetObserver(nullptr)`.
        // We MUST retain every created `transceiver.receiver` wrapper and set its `delegate = proxy`
        // so the active native observer is never cleared by a temporary wrapper's `dealloc`!
        for transceiver in pc.transceivers where transceiver.mediaType == .audio {
            var dirError: NSError?
            transceiver.setDirection(.recvOnly, error: &dirError)
            Self.applyOpusOnlyCodecPreferences(
                factory: factory,
                transceiver: transceiver,
                isSender: false
            )
            attachReceiverDelegateOnSignalingThread(transceiver.receiver)
        }

        // 4. Create raw Answer.
        let answerResult = await createAnswer(on: pc)
        guard case .success(let rawAnswer) = answerResult else {
            if case .failure(let f) = answerResult { return failAnswer(f) }
            return failAnswer(.internalError)
        }
        guard !isClosingOrClosed else { return failAnswer(.cancelled) }

        // 5. Tune Opus (and optional DTLS passive role) in local Answer prior to setLocalDescription.
        let tunedAnswerSDP: String
        do {
            var sdp = try SDPProcessor.tuneOpusInLocalSDP(rawAnswer, opus: configuration.opus)
            if configuration.receiverPassiveDTLSRole {
                sdp = try SDPProcessor.setPassiveDTLSRoleInLocalAnswer(
                    sdp,
                    remoteOfferSDP: validatedRemote.sdp
                )
            }
            tunedAnswerSDP = sdp
        } catch let err as SDPError {
            return failAnswer(err.signalFailure)
        } catch {
            return failAnswer(.internalError)
        }

        // 6. Apply local Answer and wait for full ICE gathering.
        let gatherResult = await setLocalDescriptionAndGatherFully(
            pc: pc,
            description: LKRTCSessionDescription(type: .answer, sdp: tunedAnswerSDP)
        )
        guard case .success(let gatherDurationMs) = gatherResult else {
            if case .failure(let f) = gatherResult { return failAnswer(f) }
            return failAnswer(.internalError)
        }
        guard !isClosingOrClosed else { return failAnswer(.cancelled) }

        guard let gatheredSDP = pc.localDescription?.sdp else {
            return failAnswer(.internalError)
        }

        // 7. Filter gathered local Answer strictly to boundary.localAddress.
        do {
            let validated = try SDPProcessor.filterLocalSDP(
                gatheredSDP,
                role: .answer,
                expectedLocalAddress: boundary.localAddress,
                opus: configuration.opus
            )
            let prepared = PreparedSDP(validated: validated, gatherDurationMs: gatherDurationMs)
            if let hook = testingHookBeforeAnswerReadyCommit {
                await hook(prepared)
                guard !isClosingOrClosed else { return failAnswer(.cancelled) }
            }
            stateLock.withLock { state in
                state.localValidatedSDP = validated
                state.hasAppliedAnswer = true
                state.lastGatherDurationMs = gatherDurationMs
                state.lastLocalSDPByteCount = validated.byteCount
                if state.negotiationPhase == .answering {
                    state.negotiationPhase = .negotiated
                }
            }
            testingOnMilestone?(.answerApplied, DispatchTime.now().uptimeNanoseconds)
            workQueue.async { [weak self] in
                guard let self, !self.isClosingOrClosed else { return }
                let (observedPair, policy, pcConnected) = self.stateLock.withLock { state -> (
                    SelectedCandidatePairSnapshot?,
                    CandidatePairPolicy,
                    Bool
                ) in
                    (
                        state.observedPairFromDelegate,
                        self.candidatePairPolicyLocked(state),
                        state.peerConnectionConnected
                    )
                }
                if let pair = observedPair, pair.violates(policy: policy) {
                    self.emitObservedMismatchTransport(pair: pair)
                    self.recordBoundaryViolationAndClose()
                    return
                }
                if pcConnected {
                    self.startStatsPollingIfNeeded()
                    self.scheduleBoundaryVerification()
                }
            }
            return .success(prepared)
        } catch let err as SDPError {
            return failAnswer(err.signalFailure)
        } catch {
            return failAnswer(.internalError)
        }
    }

    // MARK: - Gate, Control, Boundary, Stats, Close

    private func onWorkQueueSync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: workQueueKey) != nil {
            return body()
        }
        return workQueue.sync(execute: body)
    }

    /// Sets the external machine gate using an independent monotonic sequence.
    /// Closing (`false`) sets intent, sequence, and closed word atomically in one critical section
    /// on the caller's thread before queuing on `workQueue`. Opening (`true`) is applied on
    /// `workQueue` ONLY if it is still the latest issued request; pending opens before a close are dead.
    public func setGate(_ open: Bool) {
        let (seq, entryEpoch) = authorization.beginExternalGateChange(open)
        if !open {
            invalidateOutstandingStatisticsCollector()
        }
        authorization.testingHookBeforeApplyExternalGate?(seq, open)
        let quiesceTimedOut = onWorkQueueSync { () -> Bool in
            if !open {
                let qRes = authorization.completeRevocationQuiescence(forEpoch: entryEpoch)
                if qRes.exceededTimeout {
                    return true
                }
            }
            let applied = authorization.applyExternalGateOnWorkQueue(
                sequence: seq,
                open: open,
                entryEpoch: entryEpoch
            )
            if applied && open {
                if authorization.isOpen {
                    testingOnMilestone?(.audioGateOpened, DispatchTime.now().uptimeNanoseconds)
                } else if !authorization.isBoundaryVerified && stateLock.withLock({ !$0.closing && !$0.closed && $0.peerConnectionConnected }) {
                    scheduleBoundaryVerification()
                }
            }
            return false
        }
        if quiesceTimedOut {
            failClosedOnQuiesceTimeout()
        }
    }

    /// Encodes and sends a strict wire-protocol control message over the `ctl` data channel.
    /// On send failure, closes the link and returns `false`.
    @discardableResult
    public func sendControl(_ control: Control) -> Bool {
        guard !isClosingOrClosed else { return false }
        let direction: ControlDirection = (role == .sender) ? .initiatorToResponder : .responderToInitiator
        let codec = ControlCodec(allowTestMessages: configuration.allowTestControlMessages)
        guard let payload = try? codec.encode(control, direction: direction) else {
            return false
        }

        let channel: LKRTCDataChannel? = stateLock.withLockUnchecked { state in
            guard !state.closing, !state.closed, state.controlChannelOpen else { return nil }
            return state.dataChannel
        }
        guard let channel, channel.readyState == .open else {
            close(reason: .unavailable, emitEvent: true, fromDeinit: false, preserveAcceptedControls: true)
            return false
        }

        let buffer = LKRTCDataBuffer(data: payload, isBinary: false)
        let ok = channel.sendData(buffer)
        if !ok {
            close(reason: .unavailable, emitEvent: true, fromDeinit: false, preserveAcceptedControls: true)
        }
        return ok
    }

    /// Re-verifies the local interface index and live selected candidate pair / DTLS state.
    /// Synchronously revokes authorization (recording a freshness barrier, advancing epoch,
    /// marking outstanding stats dead, and blocking reauthorization until `workQueue` completes
    /// quiescence and publishes invalidation) without waiting before enqueueing onto `workQueue`.
    public func recheckBoundary() {
        guard !isClosingOrClosed else { return }
        let inv = authorization.beginRevocationForWorkQueue()
        invalidateOutstandingStatisticsCollector()
        testingHookBeforeEnqueueRecheckWork?()
        workQueue.async { [weak self] in
            self?.performBoundaryRecheckOnWorkQueue(expectedEpoch: inv.epoch)
        }
    }

    /// Immediately gates and closes this link due to external boundary/interface loss.
    public func invalidateBoundary() {
        recordBoundaryViolationAndClose()
    }

    /// Fetches a fresh WebRTC statistics snapshot asynchronously through the single per-peer
    /// statistics collector (one native request at a time).
    /// Routes the result through the exact same serialized `workQueue` epoch -> monotonic cache-lifetime ->
    /// boundary -> packet-progress pipeline as periodic polling and verification: returns `nil` whenever
    /// the verification handler rejects the snapshot (stale epoch, pre-cache-expiry, unverified/uncertainty,
    /// or confirmed mismatch closing the link).
    public func fetchStatistics() async -> RTCStatisticsSnapshot? {
        guard !isClosingOrClosed else { return nil }
        return await withCheckedContinuation { continuation in
            let resumed = RTAtomicInt32(0)
            let finish: @Sendable (RTCStatisticsSnapshot?) -> Void = { snapshot in
                guard resumed.compareExchange(expected: 0, desired: 1) else { return }
                continuation.resume(returning: snapshot)
            }
            workQueue.async { [weak self] in
                guard let self else {
                    finish(nil)
                    return
                }
                self.enqueueExplicitStatisticsFetchOnWorkQueue(finish: finish)
            }
        }
    }

    private var isOnLinkCallbackContext: Bool {
        DispatchQueue.getSpecific(key: workQueueKey) != nil
            || DispatchQueue.getSpecific(key: eventQueueKey) != nil
            || DispatchQueue.getSpecific(key: teardownQueueKey) != nil
    }

    /// Race-free, idempotent teardown with explicit `.open` -> `.closing` -> `.closed` states.
    ///
    /// - Synchronously revokes BOTH audio paths (sender capture and receiver device playout) before
    ///   anything else on the caller's thread.
    /// - All external concurrent callers wait for ONE shared completion that finishes ONLY after
    ///   all callbacks (`workQueue`, `eventQueue`, audio adapters, WebRTC delegates) are quiet and
    ///   all resources are disposed.
    /// - Calling `close()` from inside any callback of the link itself (`onEvent`, `workQueue`,
    ///   `interfaceChecker`, `onNegotiatedCodecLogged`, etc.) runs teardown asynchronously off the
    ///   callback queue without waiting on itself, preventing deadlock.
    public func close(reason: SignalFailure = .cancelled) {
        close(reason: reason, emitEvent: true, fromDeinit: false, quiesceAlreadyTimedOut: false)
    }

    private func failClosedOnQuiesceTimeout() {
        close(reason: .unavailable, emitEvent: true, fromDeinit: false, quiesceAlreadyTimedOut: true)
    }

    private func close(
        reason: SignalFailure,
        emitEvent: Bool,
        fromDeinit: Bool,
        quiesceAlreadyTimedOut: Bool = false,
        preserveAcceptedControls: Bool = false
    ) {
        // Step 1: Synchronously revoke BOTH audio paths (sender capture AND receiver device playout)
        // and invalidate the WebRTC delegate proxy BEFORE anything else on every caller's thread.
        if !preserveAcceptedControls {
            suppressQueuedControlEventsAtomic.store(1)
        }
        _ = authorization.revoke(permanent: true, quiesce: false)
        _ = captureAdapter?.gate.closeAndAdvanceGenerationSynchronously()
        let proxyToInvalidate = stateLock.withLock { state -> RTCLinkDelegateProxy? in
            if state.inFlightStatsRequest != nil {
                state.inFlightStatsRequest?.dead = true
            }
            return state.proxy
        }
        proxyToInvalidate?.invalidate()

        enum CloseAction {
            case alreadyClosed
            case waitForCompletion(DispatchGroup)
            case runTeardown(DispatchGroup)
        }

        let action: CloseAction = closeLock.withLock { coord in
            switch coord.phase {
            case .closed:
                return .alreadyClosed
            case .closing:
                if let group = coord.completionGroup {
                    return .waitForCompletion(group)
                }
                return .alreadyClosed
            case .open:
                coord.phase = .closing
                closeStateAtomic.store(RTCLinkCloseState.closing.rawValue)
                let group = DispatchGroup()
                group.enter()
                coord.completionGroup = group
                return .runTeardown(group)
            }
        }

        let inCallback = !fromDeinit && isOnLinkCallbackContext

        switch action {
        case .alreadyClosed:
            return

        case .waitForCompletion(let group):
            if inCallback || fromDeinit {
                // We are inside a callback that teardown is waiting to drain; do NOT deadlock on ourselves!
                // Both audio paths were already synchronously revoked above.
                return
            }
            group.wait()

        case .runTeardown(let group):
            // Synchronously cancel any live outstanding negotiation waiters right on `.open -> .closing`
            // so cancellation wins atomically before any queued completion can settle on `workQueue`.
            cancelOutstandingNegotiationWaiters(reason: reason)
            if inCallback {
                // Called from a callback of the link itself (`onEvent`, `workQueue`, etc.):
                // dispatch teardown to `teardownQueue` so the callback unwinds cleanly and teardown
                // can drain `workQueue` and `eventQueue` without deadlocking!
                teardownQueue.async {
                    self.performTeardown(
                        reason: reason,
                        emitEvent: emitEvent,
                        fromDeinit: false,
                        quiesceAlreadyTimedOut: quiesceAlreadyTimedOut,
                        completionGroup: group
                    )
                }
            } else {
                performTeardown(
                    reason: reason,
                    emitEvent: emitEvent,
                    fromDeinit: fromDeinit,
                    quiesceAlreadyTimedOut: quiesceAlreadyTimedOut,
                    completionGroup: group
                )
            }
        }
    }

    private func notifyOnCloseCompletion(_ handler: @escaping @Sendable () -> Void) {
        let group: DispatchGroup? = closeLock.withLock { coord in
            if coord.phase == .closed { return nil }
            return coord.completionGroup
        }
        if let group {
            group.notify(queue: DispatchQueue.global(qos: .userInitiated), execute: handler)
        } else {
            handler()
        }
    }

    internal func waitForCloseCompletion() {
        guard !isOnLinkCallbackContext else { return }
        let group: DispatchGroup? = closeLock.withLock { coord in
            if coord.phase == .closed { return nil }
            return coord.completionGroup
        }
        group?.wait()
    }

    private func cancelOutstandingNegotiationWaiters(reason: SignalFailure) {
        let stolen = stateLock.withLock { state -> (GatherWaiter?, RemoteDescriptionWaiter?) in
            var g: GatherWaiter?
            if var waiter = state.gatherWaiter, !waiter.completed {
                waiter.completed = true
                state.gatherWaiter = nil
                g = waiter
            }
            var r: RemoteDescriptionWaiter?
            if var waiter = state.remoteDescriptionWaiter, !waiter.completed {
                waiter.completed = true
                state.remoteDescriptionWaiter = nil
                r = waiter
            }
            return (g, r)
        }
        if let gatherWaiter = stolen.0 {
            gatherCancellationWinCounter.addAndFetch(1)
            gatherWaiter.timeoutTimer?.cancel()
            gatherWaiter.onComplete(.failure(reason))
        }
        if let remoteWaiter = stolen.1 {
            remoteDescriptionCancellationWinCounter.addAndFetch(1)
            remoteWaiter.onComplete(.failure(reason))
        }
    }

    private func performTeardown(
        reason: SignalFailure,
        emitEvent: Bool,
        fromDeinit: Bool,
        quiesceAlreadyTimedOut: Bool,
        completionGroup: DispatchGroup
    ) {
        // Re-assert synchronous permanent revocation and wait boundedly (once) for admitted deliveries.
        let quiesceTimedOut: Bool
        if quiesceAlreadyTimedOut {
            _ = authorization.revoke(permanent: true, quiesce: false)
            quiesceTimedOut = true
        } else {
            let rev = authorization.revoke(permanent: true, quiesce: true)
            quiesceTimedOut = rev.quiesce.exceededTimeout
        }
        cancelOutstandingNegotiationWaiters(reason: reason)

        let resources = stateLock.withLockUnchecked { state -> (
            proxy: RTCLinkDelegateProxy?,
            pc: LKRTCPeerConnection?,
            audioTrack: LKRTCAudioTrack?,
            dc: LKRTCDataChannel?,
            factory: LKRTCPeerConnectionFactory?,
            receivers: [LKRTCRtpReceiver],
            statsTimer: DispatchSourceTimer?,
            freshnessRetryTimer: DispatchSourceTimer?,
            firstAudioPacketRetryTimer: DispatchSourceTimer?,
            statsWatchdogTimer: DispatchSourceTimer?,
            closedHandler: (@Sendable (LinkEvent) -> Void)?,
            abandonedFetchWaiters: [PendingFetchWaiter]
        ) in
            state.closing = true
            state.controlChannelOpen = false
            state.lastAuthorizedPair = nil

            let proxy = state.proxy
            let pc = state.peerConnection
            let audioTrack = state.audioTrack
            let dc = state.dataChannel
            let factory = state.factory
            let receivers = state.receiversWithDelegate
            let statsTimer = state.statsTimer
            let freshnessRetryTimer = state.freshnessRetryTimer
            let firstAudioPacketRetryTimer = state.firstAudioPacketRetryTimer

            let shouldEmit = emitEvent && !state.closedEventEmitted
            let closedHandler = shouldEmit ? state.onEvent : nil
            if shouldEmit {
                state.closedEventEmitted = true
            }

            var abandonedFetchWaiters = state.pendingFetchWaiters
            state.pendingFetchWaiters = []
            state.verificationPending = false
            state.pollPending = false
            state.firstAudioPacketFollowUpPending = false
            let statsWatchdogTimer = state.inFlightStatsRequest?.watchdogTimer
            if state.inFlightStatsRequest != nil {
                state.inFlightStatsRequest?.dead = true
                state.inFlightStatsRequest?.watchdogTimer = nil
                if let inFlightWaiters = state.inFlightStatsRequest?.fetchWaiters {
                    abandonedFetchWaiters.append(contentsOf: inFlightWaiters)
                }
                state.inFlightStatsRequest?.fetchWaiters = []
            }

            state.proxy = nil
            state.peerConnection = nil
            state.audioTrack = nil
            state.dataChannel = nil
            state.factory = nil
            state.receiversWithDelegate = []
            state.statsTimer = nil
            state.freshnessRetryTimer = nil
            state.firstAudioPacketRetryTimer = nil
            state.onEvent = nil

            return (proxy, pc, audioTrack, dc, factory, receivers, statsTimer, freshnessRetryTimer, firstAudioPacketRetryTimer, statsWatchdogTimer, closedHandler, abandonedFetchWaiters)
        }

        resources.proxy?.invalidate()
        resources.statsTimer?.cancel()
        resources.freshnessRetryTimer?.cancel()
        resources.firstAudioPacketRetryTimer?.cancel()
        resources.statsWatchdogTimer?.cancel()

        // Optional testing suspension hook while strictly in `.closing` state (after audio revocation,
        // before resource disposal / completion) to verify concurrent `close()` callers wait.
        testingHookDuringTeardownBeforeFinish?()

        // 2. Atomically retire BOTH audio adapters and hand off to their single background
        //    reclaimers (retaining `factory` until drained) BEFORE closing WebRTC PeerConnection (R1–R3).
        if let captureAdapter {
            captureAdapter.retireAndDetach(
                synchronouslyReconcileSink: !quiesceTimedOut,
                retainUntilReclaimed: resources.factory
            )
        } else {
            gate.retireSynchronously()
        }
        playoutAdapter?.retireAndDetach(retainUntilReclaimed: resources.factory)

        // 3. Detach audio track/senders and tear down WebRTC objects OFF all locks in safe native order:
        //    track disable & detach -> delegates nil -> dataChannel close -> peerConnection close -> release PC -> release Factory.
        resources.audioTrack?.isEnabled = false
        if let pc = resources.pc {
            for sender in pc.senders where sender.track?.kind == kLKRTCMediaStreamTrackKindAudio {
                sender.track = nil
                _ = pc.removeTrack(sender)
            }
        }
        for receiver in resources.receivers {
            receiver.delegate = nil
        }
        resources.dc?.delegate = nil
        resources.dc?.close()
        resources.pc?.delegate = nil
        resources.pc?.close()

        // Explicitly release PeerConnection before Factory so native threads outlive PC destruction.
        _ = resources.pc
        withExtendedLifetime(resources.factory) {}

        // 4. Quiesce `workQueue` so no queued handler remains running.
        if DispatchQueue.getSpecific(key: workQueueKey) == nil {
            workQueue.sync {}
        }

        // 5. Deliver final `.closed(reason)` once and quiesce `eventQueue` so all event callbacks
        //    have exited before `.closed` and shared completion are published.
        if DispatchQueue.getSpecific(key: eventQueueKey) == nil {
            eventQueue.sync {
                if let handler = resources.closedHandler {
                    handler(.closed(reason))
                }
            }
        } else if !fromDeinit, let handler = resources.closedHandler {
            handler(.closed(reason))
        }

        // 6. Publish `.closed` ONLY AFTER callbacks are quiet and resources are gone, then wake all waiters.
        stateLock.withLock { $0.closed = true }
        closeLock.withLock { coord in
            coord.phase = .closed
            closeStateAtomic.store(RTCLinkCloseState.closed.rawValue)
        }
        completionGroup.leave()
        for waiter in resources.abandonedFetchWaiters {
            waiter.finish(nil)
        }
    }

    // MARK: - Internal test hooks

    internal func injectSelectedPairForTesting(localSDP: String, remoteSDP: String) {
        enqueueSelectedCandidatePairChange(localSDP: localSDP, remoteSDP: remoteSDP)
    }

    internal func sendRawControlTextForTesting(_ text: String) -> Bool {
        let channel: LKRTCDataChannel? = stateLock.withLockUnchecked { state in
            guard !state.closing, !state.closed, state.controlChannelOpen else { return nil }
            return state.dataChannel
        }
        guard let channel, channel.readyState == .open else { return false }
        return channel.sendData(LKRTCDataBuffer(data: Data(text.utf8), isBinary: false))
    }

    internal func seedTransportStateForTesting(
        hasAppliedAnswer: Bool,
        iceConnected: Bool,
        peerConnectionConnected: Bool,
        expectedRemoteFingerprint: String?,
        delegatePair: SelectedCandidatePairSnapshot?,
        expectedLocalPorts: [UInt16] = [51_000],
        expectedRemotePorts: [UInt16] = [52_000]
    ) {
        workQueue.sync {
            stateLock.withLock { state in
                state.hasAppliedAnswer = hasAppliedAnswer
                state.iceConnected = iceConnected
                state.peerConnectionConnected = peerConnectionConnected
                if !expectedLocalPorts.isEmpty {
                    state.localValidatedSDP = ValidatedSDP(
                        sdp: "",
                        utf8Data: Data(),
                        sha256Fingerprint: expectedRemoteFingerprint ?? "",
                        candidatePorts: expectedLocalPorts,
                        bundleCandidatePorts: expectedLocalPorts,
                        audioMid: "0",
                        dataMid: "1",
                        opusPayloadType: 111
                    )
                } else {
                    state.localValidatedSDP = nil
                }
                if let expectedRemoteFingerprint {
                    state.remoteValidatedSDP = ValidatedSDP(
                        sdp: "",
                        utf8Data: Data(),
                        sha256Fingerprint: expectedRemoteFingerprint,
                        candidatePorts: expectedRemotePorts,
                        bundleCandidatePorts: expectedRemotePorts,
                        audioMid: "0",
                        dataMid: "1",
                        opusPayloadType: 111
                    )
                }
                state.observedPairFromDelegate = delegatePair
            }
        }
    }

    internal func evaluateBoundarySnapshotSyncForTesting(
        _ snapshot: RTCStatisticsSnapshot,
        collection: StatisticsCollectionToken? = nil
    ) {
        let token = collection ?? authorization.beginStatisticsCollection()
        workQueue.sync {
            _ = handleStatisticsResultOnWorkQueue(snapshot, collection: token, retryIfStale: true)
        }
        if isClosingOrClosed {
            waitForCloseCompletion()
        }
    }

    internal func processStatisticsSnapshotForTesting(
        _ snapshot: RTCStatisticsSnapshot,
        collection: StatisticsCollectionToken? = nil
    ) {
        let token = collection ?? authorization.beginStatisticsCollection()
        workQueue.sync {
            _ = handleStatisticsResultOnWorkQueue(snapshot, collection: token, retryIfStale: false)
        }
        if isClosingOrClosed {
            waitForCloseCompletion()
        }
    }

    internal func triggerPeriodicStatsPollForTesting() {
        workQueue.async { [weak self] in
            self?.pollStatsOnceOnWorkQueue()
        }
    }

    internal func injectIceConnectionStateForTesting(_ newState: LKRTCIceConnectionState) {
        enqueueIceConnectionStateChange(newState)
    }

    internal func injectPeerConnectionStateForTesting(_ newState: LKRTCPeerConnectionState) {
        enqueuePeerConnectionStateChange(newState)
    }

    internal var testingHasActivePeerConnection: Bool {
        stateLock.withLock { $0.peerConnection != nil }
    }

    internal var testingHasActiveAudioTrack: Bool {
        stateLock.withLock { $0.audioTrack != nil }
    }

    internal func injectDataChannelStateForTesting(_ newState: LKRTCDataChannelState) {
        let dc = stateLock.withLockUnchecked { $0.dataChannel }
        enqueueDataChannelStateChange(newState, from: dc)
    }

    internal func injectDataChannelMessageForTesting(data: Data, isBinary: Bool = false) {
        let (dc, proxy) = stateLock.withLockUnchecked { ($0.dataChannel, $0.proxy) }
        if let dc, let proxy {
            proxy.dataChannel(dc, didReceiveMessageWith: LKRTCDataBuffer(data: data, isBinary: isBinary))
        } else {
            enqueueDataChannelMessage(data: data, isBinary: isBinary, from: dc)
        }
    }

    internal func injectIncomingDataChannelForTesting(_ channel: LKRTCDataChannel) {
        handleIncomingDataChannelOnSignalingThread(channel)
    }

    internal func blockEventQueueForTesting(until semaphore: DispatchSemaphore, entered: DispatchSemaphore) {
        eventQueue.async {
            entered.signal()
            semaphore.wait()
        }
    }

    internal func flushEventQueueSyncForTesting() {
        eventQueue.sync {}
    }

    internal var isControlEventDeliverySuppressedForTesting: Bool {
        suppressQueuedControlEventsAtomic.load() != 0
    }

    internal var firstAudioPacketCallbackMonotonicNsForTesting: UInt64? {
        stateLock.withLock { $0.firstAudioPacketCallbackMonotonicNs }
    }

    internal var firstAudioPacketRetryCountForTesting: Int {
        stateLock.withLock { $0.firstAudioPacketRetryUsed ? 1 : 0 }
    }

    internal func injectFirstAudioPacketReceivedForTesting() {
        enqueueFirstAudioPacketReceived()
    }

    internal func blockWorkQueueForTesting(until semaphore: DispatchSemaphore, entered: DispatchSemaphore) {
        workQueue.async {
            entered.signal()
            semaphore.wait()
        }
    }

    internal func flushWorkQueueSyncForTesting() {
        workQueue.sync {}
        if isClosingOrClosed {
            waitForCloseCompletion()
        }
    }

    internal func flushWorkQueueForTesting() async {
        await withCheckedContinuation { continuation in
            workQueue.async {
                continuation.resume()
            }
        }
        if isClosingOrClosed {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                notifyOnCloseCompletion {
                    continuation.resume()
                }
            }
        }
    }

    internal var isICEConnectedForTesting: Bool {
        stateLock.withLock { $0.iceConnected }
    }

    internal var statisticsQueryCountForTesting: Int {
        stateLock.withLock { $0.statisticsQueryCount }
    }

    internal var isVerificationPendingForTesting: Bool {
        stateLock.withLock { $0.verificationPending }
    }

    internal var staleCacheRejectCountForTesting: Int {
        stateLock.withLock { $0.staleCacheRejectCount }
    }

    internal var staleEpochDiscardCountForTesting: Int {
        stateLock.withLock { $0.staleEpochDiscardCount }
    }

    internal var maxConcurrentNativeStatsRequestsForTesting: Int {
        stateLock.withLock { $0.maxConcurrentNativeStatsRequests }
    }

    internal var discardedDeadStatsCountForTesting: Int {
        stateLock.withLock { $0.discardedDeadStatsCount }
    }

    internal var hasInFlightStatsRequestForTesting: Bool {
        stateLock.withLock { $0.inFlightStatsRequest != nil }
    }

    internal var statsWatchdogTimeoutCountForTesting: Int {
        stateLock.withLock { $0.statsWatchdogTimeoutCount }
    }

    internal func triggerStatsWatchdogExpiryForTesting(requestID: UInt64) {
        workQueue.sync {
            handleStatisticsRequestWatchdogExpiryOnWorkQueue(requestID: requestID)
        }
        if isClosingOrClosed {
            waitForCloseCompletion()
        }
    }

    internal var supersededInvalidationDropCountForTesting: Int {
        stateLock.withLock { $0.supersededInvalidationDropCount }
    }

    internal func injectSupersededInvalidationNoticeForTesting(epoch: UInt64) {
        workQueue.sync {
            let (ice, dtls) = stateLock.withLock { ($0.iceConnected, $0.dtlsConnected) }
            publishInvalidationNoticeIfUnsupersededOnWorkQueue(
                forEpoch: epoch,
                iceConnected: ice,
                dtlsConnected: dtls
            )
        }
    }

    internal var testingGatherCancellationWins: Int32 {
        gatherCancellationWinCounter.load()
    }

    internal var testingRemoteDescriptionCancellationWins: Int32 {
        remoteDescriptionCancellationWinCounter.load()
    }

    internal var hasAppliedAnswerForTesting: Bool {
        stateLock.withLock { $0.hasAppliedAnswer }
    }

    // MARK: - Delegate event routing (never blocks WebRTC signaling/worker threads)

    fileprivate func enqueueIceConnectionStateChange(_ newState: LKRTCIceConnectionState) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected || newState == .completed)
        let invEpoch: UInt64? = isConnected
            ? nil
            : authorization.beginRevocationForWorkQueue().epoch
        if !isConnected {
            invalidateOutstandingStatisticsCollector()
        }
        workQueue.async { [weak self] in
            self?.handleIceConnectionStateOnWorkQueue(newState, invalidationEpoch: invEpoch)
        }
    }

    fileprivate func enqueuePeerConnectionStateChange(_ newState: LKRTCPeerConnectionState) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected)
        if isConnected {
            testingOnMilestone?(.dtlsConnected, DispatchTime.now().uptimeNanoseconds)
        }
        let invEpoch: UInt64? = isConnected
            ? nil
            : authorization.beginRevocationForWorkQueue().epoch
        if !isConnected {
            invalidateOutstandingStatisticsCollector()
        }
        workQueue.async { [weak self] in
            self?.handlePeerConnectionStateOnWorkQueue(newState, invalidationEpoch: invEpoch)
        }
    }

    fileprivate func enqueueIceGatheringStateChange(_ newState: LKRTCIceGatheringState, operationID: UInt64? = nil) {
        guard !isClosingOrClosed else { return }
        workQueue.async { [weak self] in
            self?.handleIceGatheringStateOnWorkQueue(newState, expectedOperationID: operationID)
        }
    }

    fileprivate func enqueueSelectedCandidatePairChange(localSDP: String, remoteSDP: String) {
        guard !isClosingOrClosed else { return }
        testingOnMilestone?(.pairSelected, DispatchTime.now().uptimeNanoseconds)
        // Any candidate pair change revokes authorization and records a freshness deadline SYNCHRONOUSLY
        // without blocking WebRTC's signaling thread; workQueue completes bounded quiescence and
        // publishes invalidation ahead of reauthorization.
        let inv = authorization.beginRevocationForWorkQueue()
        invalidateOutstandingStatisticsCollector()
        workQueue.async { [weak self] in
            self?.handleSelectedCandidatePairOnWorkQueue(
                localSDP: localSDP,
                remoteSDP: remoteSDP,
                expectedEpoch: inv.epoch,
                wasVerifiedBeforeChange: inv.wasVerified
            )
        }
    }

    fileprivate func handleIncomingDataChannelOnSignalingThread(_ channel: LKRTCDataChannel) {
        guard !isClosingOrClosed else { return }

        // Strictly validate incoming wire-protocol control channel metadata on Receiver:
        // must be reliable (both maxRetransmits and maxPacketLifeTime unset == UInt16.max),
        // ordered, in-band (not negotiated), label "ctl", empty protocol.
        guard role == .receiver,
              channel.label == "ctl",
              channel.isOrdered,
              channel.maxRetransmits == UInt16.max,
              channel.maxPacketLifeTime == UInt16.max,
              channel.protocol.isEmpty,
              !channel.isNegotiated else {
            workQueue.async { [weak self] in
                self?.close(reason: .malformed)
            }
            return
        }

        let (proxy, accepted): (RTCLinkDelegateProxy?, Bool) = stateLock.withLockUnchecked { state in
            guard !state.closing, !state.closed, state.dataChannel == nil, let proxy = state.proxy else {
                return (nil, false)
            }
            state.dataChannel = channel
            state.controlChannelAccepted = true
            return (proxy, true)
        }

        guard accepted, let proxy else {
            // Unexpected duplicate data channel.
            workQueue.async { [weak self] in
                self?.close(reason: .malformed)
            }
            return
        }

        // Register delegate OFF all locks per RTCDataChannel.h, then immediately read readyState.
        installControlChannelDelegate(channel, proxy: proxy)
    }

    private func installControlChannelDelegate(_ channel: LKRTCDataChannel, proxy: RTCLinkDelegateProxy) {
        channel.delegate = proxy
        testingOnControlChannelDelegateInstalled?(channel, proxy)
        let currentState = testingInitialControlChannelStateOverride ?? channel.readyState
        if currentState == .open || currentState == .closed {
            enqueueDataChannelStateChange(currentState, from: channel)
        }
    }

    fileprivate func attachReceiverDelegateOnSignalingThread(_ receiver: LKRTCRtpReceiver) {
        guard !isClosingOrClosed else { return }
        let retainByIdentity = configuration.retainReceiverWrappersByIdentity
        let proxy: RTCLinkDelegateProxy? = stateLock.withLockUnchecked { state in
            guard !state.closing, !state.closed, let proxy = state.proxy else { return nil }
            // Retain every ObjC `LKRTCRtpReceiver` wrapper whose `init` installed an observer on
            // the native receiver so its `dealloc` cannot call `SetObserver(nullptr)` early.
            let alreadyRetained = retainByIdentity
                ? state.receiversWithDelegate.contains(where: { $0 === receiver })
                : state.receiversWithDelegate.contains(where: { $0.isEqual(receiver) })
            if !alreadyRetained {
                state.receiversWithDelegate.append(receiver)
            }
            return proxy
        }
        if let proxy {
            receiver.delegate = proxy
        }
    }

    fileprivate func enqueueDataChannelStateChange(_ state: LKRTCDataChannelState, from channel: LKRTCDataChannel? = nil) {
        guard !isClosingOrClosed else { return }
        let channelBox = RTUncheckedSendable(channel)
        workQueue.async { [weak self] in
            self?.handleDataChannelStateOnWorkQueue(state, from: channelBox.value)
        }
    }

    fileprivate func enqueueDataChannelMessage(data: Data, isBinary: Bool, from channel: LKRTCDataChannel? = nil) {
        guard !isClosingOrClosed else { return }
        let channelBox = RTUncheckedSendable(channel)
        workQueue.async { [weak self] in
            self?.handleDataChannelMessageOnWorkQueue(data: data, isBinary: isBinary, from: channelBox.value)
        }
    }

    fileprivate func enqueueFirstAudioPacketReceived() {
        guard !isClosingOrClosed else { return }
        let callbackMonotonicNs = configuration.monotonicClockNs()
        testingOnMilestone?(.firstAudioRtpReceived, DispatchTime.now().uptimeNanoseconds)
        workQueue.async { [weak self] in
            self?.handleFirstAudioPacketReceivedOnWorkQueue(atMonotonicNs: callbackMonotonicNs)
        }
    }

    private func handleFirstAudioPacketReceivedOnWorkQueue(atMonotonicNs callbackMonotonicNs: UInt64) {
        guard !isClosingOrClosed else { return }
        let shouldDrive = stateLock.withLock { state -> Bool in
            guard !state.closing, !state.closed else { return false }
            if state.firstAudioPacketCallbackMonotonicNs == nil {
                state.firstAudioPacketCallbackMonotonicNs = callbackMonotonicNs
            }
            guard state.lastReportedRxPackets == 0 else {
                state.firstAudioPacketFollowUpPending = false
                return false
            }
            if !state.firstAudioPacketRetryUsed {
                state.firstAudioPacketFollowUpPending = true
            }
            guard state.peerConnectionConnected else { return false }
            state.pollPending = true
            return true
        }
        if shouldDrive {
            driveStatisticsCollectorOnWorkQueue()
        }
    }

    // MARK: - Serialized workQueue handlers

    private func handleIceConnectionStateOnWorkQueue(
        _ newState: LKRTCIceConnectionState,
        invalidationEpoch: UInt64?
    ) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected || newState == .completed)
        let isCompleted = (newState == .completed)

        if !isConnected, let invEpoch = invalidationEpoch {
            // Complete control-side bounded quiescence of already-admitted deliveries BEFORE
            // declaring the boundary transition complete; fail closed permanently on timeout.
            let qRes = authorization.completeRevocationQuiescence(
                forEpoch: invEpoch,
                clearsWorkQueueRevocation: true
            )
            if qRes.exceededTimeout {
                failClosedOnQuiesceTimeout()
                return
            }
        }

        let snapshot = stateLock.withLock { state -> (peerConnReady: Bool, dtlsConnected: Bool) in
            state.iceConnected = isConnected
            if isCompleted {
                state.iceCompleted = true
            } else if !isConnected {
                state.iceCompleted = false
            }
            return (state.peerConnectionConnected, state.dtlsConnected)
        }

        if newState == .failed {
            close(reason: .unavailable, emitEvent: true, fromDeinit: false, preserveAcceptedControls: true)
            return
        }

        if !isConnected, let invEpoch = invalidationEpoch {
            publishInvalidationNoticeIfUnsupersededOnWorkQueue(
                forEpoch: invEpoch,
                iceConnected: false,
                dtlsConnected: snapshot.dtlsConnected
            )
        } else if snapshot.peerConnReady {
            scheduleBoundaryVerification()
        }
    }

    private func handlePeerConnectionStateOnWorkQueue(
        _ newState: LKRTCPeerConnectionState,
        invalidationEpoch: UInt64?
    ) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected)

        if !isConnected, let invEpoch = invalidationEpoch {
            let qRes = authorization.completeRevocationQuiescence(
                forEpoch: invEpoch,
                clearsWorkQueueRevocation: true
            )
            if qRes.exceededTimeout {
                failClosedOnQuiesceTimeout()
                return
            }
        }

        let iceConnected = stateLock.withLock { state -> Bool in
            state.peerConnectionConnected = isConnected
            if !isConnected {
                state.dtlsConnected = false
            }
            return state.iceConnected
        }

        if newState == .failed {
            close(reason: .unavailable, emitEvent: true, fromDeinit: false, preserveAcceptedControls: true)
            return
        }

        if !isConnected, let invEpoch = invalidationEpoch {
            publishInvalidationNoticeIfUnsupersededOnWorkQueue(
                forEpoch: invEpoch,
                iceConnected: iceConnected,
                dtlsConnected: false
            )
        } else {
            startStatsPollingIfNeeded()
            scheduleBoundaryVerification()
        }
    }

    private func handleIceGatheringStateOnWorkQueue(
        _ newState: LKRTCIceGatheringState,
        expectedOperationID: UInt64? = nil
    ) {
        guard !isClosingOrClosed else { return }
        let transition = stateLock.withLock { state -> (
            notifyGatheringHook: Bool,
            waiterToFinish: GatherWaiter?
        ) in
            state.iceGatheringState = newState
            if newState == .gathering {
                let liveWaiter = (state.gatherWaiter != nil && state.gatherWaiter?.completed == false)
                return (liveWaiter && role == .sender, nil)
            }
            guard newState == .complete, var waiter = state.gatherWaiter, !waiter.completed else {
                return (false, nil)
            }
            if let expectedOperationID, waiter.operationID != expectedOperationID {
                return (false, nil)
            }
            waiter.completed = true
            state.gatherWaiter = nil
            return (false, waiter)
        }
        if transition.notifyGatheringHook {
            // Fire gathering cancellation hook strictly from an observed `.gathering`
            // transition while `gatherWaiter` is still live and uncompleted.
            testingHookOnPhaseEntered?(.gatheringLocalOffer)
            return
        }
        if let waiter = transition.waiterToFinish {
            waiter.timeoutTimer?.cancel()
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - waiter.startUptimeNs) / 1_000_000.0
            waiter.onComplete(.success(elapsedMs))
        }
    }

    private func handleSelectedCandidatePairOnWorkQueue(
        localSDP: String,
        remoteSDP: String,
        expectedEpoch: UInt64,
        wasVerifiedBeforeChange: Bool
    ) {
        guard !isClosingOrClosed else { return }

        guard let local = ParsedICECandidate.parse(localSDP, requireAttributePrefix: false),
              let remote = ParsedICECandidate.parse(remoteSDP, requireAttributePrefix: false) else {
            recordBoundaryViolationAndClose()
            return
        }

        let pair = SelectedCandidatePairSnapshot(
            localAddress: local.address,
            localPort: local.port,
            localProtocol: local.transport,
            localCandidateType: local.type,
            localNetworkType: nil,
            remoteAddress: remote.address,
            remotePort: remote.port,
            remoteProtocol: remote.transport,
            remoteCandidateType: remote.type,
            state: "succeeded",
            nominated: true,
            currentRoundTripTimeMs: nil
        )

        let snapshot = stateLock.withLock { state -> (
            wasVerified: Bool,
            peerConnConnected: Bool,
            iceCompleted: Bool,
            iceConnected: Bool,
            dtlsConnected: Bool,
            policy: CandidatePairPolicy
        ) in
            state.observedPairFromDelegate = pair
            return (
                wasVerifiedBeforeChange,
                state.peerConnectionConnected,
                state.iceCompleted,
                state.iceConnected,
                state.dtlsConnected,
                self.candidatePairPolicyLocked(state)
            )
        }

        if pair.violates(policy: snapshot.policy) {
            // Zero grace period: any confirmed selected candidate pair
            // violating the role-specific boundary policy immediately gates, counts, and closes
            // through the common bounded close path preserving `.boundaryViolation`.
            // (Note: `didChangeLocalCandidate` only fires for selected candidate pairs, never unselected checks.)
            emitObservedMismatchTransport(pair: pair)
            recordBoundaryViolationAndClose()
            return
        }

        guard configuration.interfaceChecker.verify(
            localAddress: boundary.localAddress,
            interfaceIndex: boundary.localInterfaceIndex
        ) else {
            emitObservedMismatchTransport(pair: pair)
            recordBoundaryViolationAndClose()
            return
        }

        // Complete control-side bounded quiescence of already-admitted deliveries BEFORE
        // declaring the pair-change boundary transition complete; fail closed permanently on timeout.
        let qRes = authorization.completeRevocationQuiescence(
            forEpoch: expectedEpoch,
            clearsWorkQueueRevocation: true
        )
        if qRes.exceededTimeout {
            failClosedOnQuiesceTimeout()
            return
        }

        publishInvalidationNoticeIfUnsupersededOnWorkQueue(
            forEpoch: expectedEpoch,
            iceConnected: snapshot.iceConnected,
            dtlsConnected: snapshot.dtlsConnected
        )

        // Pair matches boundary so far; once DTLS is connected, re-verify via stats at the new generation.
        if (snapshot.peerConnConnected || snapshot.wasVerified) && authorization.currentEpoch == expectedEpoch {
            scheduleBoundaryVerification()
        }
    }

    /// Single work-queue operation publishing `.channelOpen` at most once for the link's
    /// accepted `ctl` channel. Returns `true` iff the link remains open.
    @discardableResult
    private func publishControlChannelOpenOnWorkQueue() -> Bool {
        guard !isClosingOrClosed else { return false }
        let outcome = stateLock.withLock { state -> (alive: Bool, newlyPublished: Bool) in
            guard !state.closing, !state.closed, state.controlChannelAccepted else {
                return (false, false)
            }
            if state.controlChannelOpenPublished {
                state.controlChannelOpen = true
                return (true, false)
            }
            state.controlChannelOpenPublished = true
            state.controlChannelOpen = true
            return (true, true)
        }
        if outcome.newlyPublished {
            testingOnMilestone?(.ctlOpen, DispatchTime.now().uptimeNanoseconds)
            emit(.channelOpen, preserveOnRemoteClose: true)
        }
        return outcome.alive
    }

    private func isAcceptedControlChannel(_ channel: LKRTCDataChannel?) -> Bool {
        stateLock.withLockUnchecked { state in
            guard !state.closing, !state.closed, state.controlChannelAccepted else { return false }
            if let channel {
                return state.dataChannel === channel
            }
            return true
        }
    }

    private func handleDataChannelStateOnWorkQueue(
        _ newState: LKRTCDataChannelState,
        from channel: LKRTCDataChannel?
    ) {
        guard !isClosingOrClosed, isAcceptedControlChannel(channel) else { return }
        switch newState {
        case .open:
            _ = publishControlChannelOpenOnWorkQueue()
        case .closed:
            stateLock.withLock { state in
                state.controlChannelOpen = false
            }
            // Close on every terminal channel closure while preserving FIFO delivery of
            // already-accepted `.channelOpen` and `.control(...)` events.
            close(reason: .unavailable, emitEvent: true, fromDeinit: false, preserveAcceptedControls: true)
        default:
            break
        }
    }

    private func handleDataChannelMessageOnWorkQueue(
        data: Data,
        isBinary: Bool,
        from channel: LKRTCDataChannel?
    ) {
        guard !isClosingOrClosed, isAcceptedControlChannel(channel) else { return }
        guard !isBinary else {
            close(reason: .malformed)
            return
        }

        let expectedDirection: ControlDirection = (role == .sender) ? .responderToInitiator : .initiatorToResponder
        let codec = ControlCodec(allowTestMessages: configuration.allowTestControlMessages)
        let decoded: Control
        do {
            decoded = try codec.decode(data, direction: expectedDirection)
        } catch {
            close(reason: .malformed)
            return
        }

        // publish `.channelOpen` exactly once before the first valid control message.
        guard publishControlChannelOpenOnWorkQueue() else { return }

        // Drop stale sequence numbers
        let seq = Self.sequenceNumber(of: decoded)
        let shouldDeliver = stateLock.withLock { state -> Bool in
            guard !state.closing, !state.closed else { return false }
            if seq <= state.lastSeenControlSeq {
                return false
            }
            state.lastSeenControlSeq = seq
            return true
        }
        guard shouldDeliver else { return }

        emit(.control(decoded), preserveOnRemoteClose: true)
    }

    // MARK: - Boundary verification engine

    /// Publishes `.transport(..., selected: nil)` strictly on `workQueue` ahead of any later readiness,
    /// dropping any invalidation notice superseded by an already-published or already-verified epoch
    /// .
    private func publishInvalidationNoticeIfUnsupersededOnWorkQueue(
        forEpoch epoch: UInt64,
        iceConnected: Bool,
        dtlsConnected: Bool
    ) {
        let shouldEmit = stateLock.withLock { state -> Bool in
            guard !state.closing, !state.closed, !authorization.isPermanentlyRevoked else {
                return false
            }
            if epoch <= state.publishedReadinessEpoch || authorization.isBoundaryVerified {
                state.supersededInvalidationDropCount += 1
                return false
            }
            guard state.publishedSelectedReady else {
                return false
            }
            state.publishedSelectedReady = false
            return true
        }
        if shouldEmit {
            emit(.transport(iceConnected: iceConnected, dtlsConnected: dtlsConnected, selected: nil))
        }
    }

    private func dropVerificationOnUncertainty() {
        let inv = authorization.beginRevocationForWorkQueue()
        invalidateOutstandingStatisticsCollector()
        let qRes = authorization.completeRevocationQuiescence(
            forEpoch: inv.epoch,
            clearsWorkQueueRevocation: true
        )
        if qRes.exceededTimeout {
            failClosedOnQuiesceTimeout()
            return
        }
        let transportState = stateLock.withLock { state -> (ice: Bool, dtls: Bool) in
            (state.iceConnected, state.dtlsConnected)
        }
        publishInvalidationNoticeIfUnsupersededOnWorkQueue(
            forEpoch: inv.epoch,
            iceConnected: transportState.ice,
            dtlsConnected: transportState.dtls
        )
    }

    private func performBoundaryRecheckOnWorkQueue(expectedEpoch: UInt64) {
        guard !isClosingOrClosed else { return }
        // Immediately check local interface index first so a confirmed boundary loss enters the
        // common bounded `.boundaryViolation` close path even if a capture callback is stalled.
        guard configuration.interfaceChecker.verify(
            localAddress: boundary.localAddress,
            interfaceIndex: boundary.localInterfaceIndex
        ) else {
            recordBoundaryViolationAndClose()
            return
        }
        let qRes = authorization.completeRevocationQuiescence(
            forEpoch: expectedEpoch,
            clearsWorkQueueRevocation: true
        )
        if qRes.exceededTimeout {
            failClosedOnQuiesceTimeout()
            return
        }
        guard !isClosingOrClosed, !authorization.isPermanentlyRevoked else { return }

        let transportState = stateLock.withLock { ($0.iceConnected, $0.dtlsConnected) }
        publishInvalidationNoticeIfUnsupersededOnWorkQueue(
            forEpoch: expectedEpoch,
            iceConnected: transportState.0,
            dtlsConnected: transportState.1
        )
        // Authorization was already revoked synchronously in `recheckBoundary()`, quiesced on
        // `workQueue`, and its invalidation notice was published ahead of any reauthorization.
        // Schedule fresh stats verification tagged with the new epoch once the cache lifetime elapses.
        if authorization.currentEpoch == expectedEpoch {
            scheduleBoundaryVerification()
        }
    }

    private func cancelFreshnessRetryOnWorkQueue() {
        let timer = stateLock.withLock { state -> DispatchSourceTimer? in
            let t = state.freshnessRetryTimer
            state.freshnessRetryTimer = nil
            return t
        }
        timer?.cancel()
    }

    /// Schedules one deduplicated retry on `workQueue` until WebRTC's monotonic statistics cache
    /// lifetime following the last revocation has passed.
    private func scheduleFreshnessRetryOnWorkQueue(waitNs: UInt64? = nil) {
        guard !isClosingOrClosed else { return }
        let delayNs: Int
        if let overrideMs = configuration.testingFreshnessRetryDelayMs {
            delayNs = max(1, overrideMs) * 1_000_000
        } else {
            let remaining = waitNs ?? authorization.remainingFreshnessWaitNs()
            // Add a 1 ms margin above the exact monotonic deadline and clamp to [1 ms, 1 s].
            let clamped = min(UInt64(1_000_000_000), max(UInt64(1_000_000), remaining &+ 1_000_000))
            delayNs = Int(clamped)
        }
        stateLock.withLock { state in
            guard !state.closing, !state.closed, state.peerConnectionConnected, state.freshnessRetryTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: workQueue)
            timer.schedule(deadline: .now() + .nanoseconds(delayNs))
            timer.setEventHandler { [weak self] in
                guard let self, !self.isClosingOrClosed else { return }
                let staleTimer = self.stateLock.withLock { state -> DispatchSourceTimer? in
                    let t = state.freshnessRetryTimer
                    state.freshnessRetryTimer = nil
                    return t
                }
                staleTimer?.cancel()
                self.scheduleBoundaryVerification()
            }
            state.freshnessRetryTimer = timer
            timer.resume()
        }
    }

    // MARK: - Single per-peer statistics collector

    /// Marks any outstanding native statistics request dead so its result is drained and dropped
    /// before any fresh native request is issued, and fails any pending fetch waiters from older epochs.
    private func invalidateOutstandingStatisticsCollector() {
        let currentEpoch = authorization.currentEpoch
        let stalePending: [PendingFetchWaiter] = stateLock.withLock { state in
            state.lastAuthorizedPair = nil
            if state.inFlightStatsRequest != nil {
                state.inFlightStatsRequest?.dead = true
            }
            guard !state.pendingFetchWaiters.isEmpty else { return [] }
            var keep: [PendingFetchWaiter] = []
            var drop: [PendingFetchWaiter] = []
            for waiter in state.pendingFetchWaiters {
                if waiter.epoch == currentEpoch {
                    keep.append(waiter)
                } else {
                    drop.append(waiter)
                }
            }
            state.pendingFetchWaiters = keep
            return drop
        }
        for waiter in stalePending {
            waiter.finish(nil)
        }
    }

    private func scheduleBoundaryVerification() {
        guard !isClosingOrClosed else { return }
        if DispatchQueue.getSpecific(key: workQueueKey) != nil {
            requestVerificationOnWorkQueue()
        } else {
            workQueue.async { [weak self] in
                self?.requestVerificationOnWorkQueue()
            }
        }
    }

    private func requestVerificationOnWorkQueue() {
        guard !isClosingOrClosed else { return }
        let shouldDrive = stateLock.withLock { state -> Bool in
            guard !state.closing, !state.closed else { return false }
            state.verificationPending = true
            return state.peerConnectionConnected
        }
        if shouldDrive {
            driveStatisticsCollectorOnWorkQueue()
        }
    }

    private func enqueueExplicitStatisticsFetchOnWorkQueue(
        finish: @escaping @Sendable (RTCStatisticsSnapshot?) -> Void
    ) {
        guard !isClosingOrClosed,
              !authorization.isPermanentlyRevoked,
              !authorization.isRevocationDraining,
              !authorization.hasPendingWorkQueueRevocation else {
            finish(nil)
            return
        }
        let connected = stateLock.withLock { !$0.closing && !$0.closed && $0.peerConnectionConnected }
        guard connected else {
            finish(nil)
            return
        }

        let probe = authorization.beginStatisticsCollection()
        guard probe.isEligibleForFreshness else {
            stateLock.withLock { $0.staleCacheRejectCount += 1 }
            scheduleFreshnessRetryOnWorkQueue(waitNs: probe.remainingCacheWaitNs)
            finish(nil)
            return
        }

        let waiter = PendingFetchWaiter(epoch: probe.epoch, finish: finish)
        let action: (needDrive: Bool, rejectedImmediately: Bool) = stateLock.withLock { state in
            guard !state.closing, !state.closed, state.peerConnectionConnected else {
                return (false, true)
            }
            if var active = state.inFlightStatsRequest {
                let activeDead = active.dead || active.collection.epoch != probe.epoch
                if activeDead {
                    // Outstanding native collection is dead: NEVER issue a second native request yet
                    // (WebRTC would coalesce into the stalled pre-revocation collection!).
                    // Queue this fresh fetch behind draining & dropping the dead request.
                    active.dead = true
                    state.inFlightStatsRequest = active
                    state.pendingFetchWaiters.append(waiter)
                    return (false, false)
                } else {
                    // Live current-epoch post-freshness request is already in flight: share its result.
                    active.fetchWaiters.append(waiter)
                    state.inFlightStatsRequest = active
                    return (false, false)
                }
            }
            state.pendingFetchWaiters.append(waiter)
            return (true, false)
        }

        if action.rejectedImmediately {
            finish(nil)
            return
        }
        if action.needDrive {
            driveStatisticsCollectorOnWorkQueue()
        }
    }

    /// Single serialized dispatch loop on `workQueue` for verification, periodic polling, and explicit
    /// `fetchStatistics()`. Guarantees at most ONE native statistics request is outstanding per peer
    /// connection at any moment; invalidated requests are drained and dropped before issuing a fresh one.
    private func driveStatisticsCollectorOnWorkQueue() {
        let currentEpoch = authorization.currentEpoch
        let permanentlyRevoked = authorization.isPermanentlyRevoked
        let drainingOrPendingInvalidation = authorization.isRevocationDraining || authorization.hasPendingWorkQueueRevocation

        let preCheck = stateLock.withLock { state -> (
            canIssue: Bool,
            staleWaiters: [PendingFetchWaiter]
        ) in
            if state.closing || state.closed || permanentlyRevoked {
                let all = state.pendingFetchWaiters
                state.pendingFetchWaiters = []
                state.verificationPending = false
                state.pollPending = false
                return (false, all)
            }

            var stale: [PendingFetchWaiter] = []
            if !state.pendingFetchWaiters.isEmpty {
                var keep: [PendingFetchWaiter] = []
                for w in state.pendingFetchWaiters {
                    if w.epoch == currentEpoch {
                        keep.append(w)
                    } else {
                        stale.append(w)
                    }
                }
                state.pendingFetchWaiters = keep
            }

            if drainingOrPendingInvalidation {
                // Do not issue fresh stats requests while admitted callbacks are still draining
                // or a workQueue invalidation notice is still pending ahead of reauthorization.
                let drop = stale + state.pendingFetchWaiters
                state.pendingFetchWaiters = []
                return (false, drop)
            }

            if var active = state.inFlightStatsRequest {
                if active.collection.epoch != currentEpoch {
                    active.dead = true
                    state.inFlightStatsRequest = active
                }
                // Wait until the outstanding native request drains before issuing any new one.
                return (false, stale)
            }

            guard state.peerConnectionConnected else {
                let drop = stale + state.pendingFetchWaiters
                state.pendingFetchWaiters = []
                return (false, drop)
            }

            let hasWork = state.verificationPending || state.pollPending || !state.pendingFetchWaiters.isEmpty
            return (hasWork, stale)
        }

        for w in preCheck.staleWaiters {
            w.finish(nil)
        }
        guard preCheck.canIssue else { return }

        let collection = authorization.beginStatisticsCollection()
        guard collection.isEligibleForFreshness else {
            let droppedFetchWaiters: [PendingFetchWaiter] = stateLock.withLock { state in
                state.staleCacheRejectCount += 1
                let dropped = state.pendingFetchWaiters
                state.pendingFetchWaiters = []
                if state.pollPending {
                    state.verificationPending = true
                    state.pollPending = false
                }
                return dropped
            }
            for w in droppedFetchWaiters {
                w.finish(nil)
            }
            scheduleFreshnessRetryOnWorkQueue(waitNs: collection.remainingCacheWaitNs)
            return
        }

        enum NativeDispatchTarget {
            case requester(@Sendable (UInt64, @escaping @Sendable (RTCStatisticsSnapshot?) -> Void) -> Void)
            case provider(@Sendable () -> RTCStatisticsSnapshot?)
            case peerConnection(LKRTCPeerConnection, RTCLinkDelegateProxy, RTCStatisticsSnapshot?, Int)
        }

        let start = stateLock.withLockUnchecked { state -> (
            requestID: UInt64,
            target: NativeDispatchTarget?,
            rejectedWaiters: [PendingFetchWaiter]
        ) in
            guard !state.closing, !state.closed, !authorization.isPermanentlyRevoked,
                  state.peerConnectionConnected, state.inFlightStatsRequest == nil else {
                return (0, nil, [])
            }
            var attached: [PendingFetchWaiter] = []
            var rejected: [PendingFetchWaiter] = []
            for w in state.pendingFetchWaiters {
                if w.epoch == collection.epoch {
                    attached.append(w)
                } else {
                    rejected.append(w)
                }
            }
            state.pendingFetchWaiters = []

            let includesVerification = state.verificationPending
            let forFirstAudioFollowUp = state.firstAudioPacketFollowUpPending
            let hasWork = includesVerification || state.pollPending || !attached.isEmpty
            guard hasWork else { return (0, nil, rejected) }

            let target: NativeDispatchTarget?
            if let requester = configuration.testingNativeStatsRequester {
                target = .requester(requester)
            } else if let provider = configuration.testingStatsProvider {
                target = .provider(provider)
            } else if let pc = state.peerConnection, let proxy = state.proxy, !proxy.isInvalidated {
                let baseline = state.mediaRateBaseline ?? state.lastStatistics
                target = .peerConnection(pc, proxy, baseline, configuration.opus.ptimeMs)
            } else {
                target = nil
            }

            guard let target else {
                rejected.append(contentsOf: attached)
                return (0, nil, rejected)
            }

            state.verificationPending = false
            state.pollPending = false
            state.firstAudioPacketFollowUpPending = false
            state.nextStatsRequestID &+= 1
            let reqID = state.nextStatsRequestID
            let watchdogTimer: DispatchSourceTimer?
            if configuration.statsRequestTimeoutNs > 0 {
                let timer = DispatchSource.makeTimerSource(queue: workQueue)
                let clampedNs = min(configuration.statsRequestTimeoutNs, UInt64(Int.max))
                timer.schedule(deadline: .now() + .nanoseconds(Int(clampedNs)), leeway: .milliseconds(5))
                timer.setEventHandler { [weak self] in
                    self?.handleStatisticsRequestWatchdogExpiryOnWorkQueue(requestID: reqID)
                }
                watchdogTimer = timer
            } else {
                watchdogTimer = nil
            }
            state.inFlightStatsRequest = InFlightStatisticsRequest(
                requestID: reqID,
                collection: collection,
                includesVerification: includesVerification,
                forFirstAudioFollowUp: forFirstAudioFollowUp,
                dead: false,
                watchdogTimer: watchdogTimer,
                fetchWaiters: attached
            )
            watchdogTimer?.resume()
            state.statisticsQueryCount += 1
            state.activeNativeStatsRequests += 1
            if state.activeNativeStatsRequests > state.maxConcurrentNativeStatsRequests {
                state.maxConcurrentNativeStatsRequests = state.activeNativeStatsRequests
            }
            return (reqID, target, rejected)
        }

        for w in start.rejectedWaiters {
            w.finish(nil)
        }
        guard let target = start.target else { return }

        let reqID = start.requestID
        testingOnMilestone?(.statsDispatched, DispatchTime.now().uptimeNanoseconds)
        let completeNative: @Sendable (RTCStatisticsSnapshot?) -> Void = { [weak self] snapshot in
            guard let self else { return }
            self.testingOnMilestone?(.statsCompleted, DispatchTime.now().uptimeNanoseconds)
            self.workQueue.async { [weak self] in
                self?.completeNativeStatisticsRequestOnWorkQueue(requestID: reqID, snapshot: snapshot)
            }
        }

        switch target {
        case .requester(let requester):
            requester(reqID, completeNative)
        case .provider(let provider):
            DispatchQueue.global(qos: .userInitiated).async {
                completeNative(provider())
            }
        case .peerConnection(let pc, let proxy, let previous, let ptimeMs):
            pc.statistics { report in
                guard !proxy.isInvalidated else {
                    completeNative(nil)
                    return
                }
                let snapshot = RTCStatisticsParser.parse(
                    report: report,
                    previous: previous,
                    negotiatedPtimeMs: ptimeMs
                )
                completeNative(snapshot)
            }
        }
    }

    /// Monotonic per-request watchdog handler keyed by `requestID`.
    /// Claims expiry, revokes immediately, and enters common teardown (which collects and resumes
    /// all attached and queued `fetchStatistics()` waiters with `nil`).
    private func handleStatisticsRequestWatchdogExpiryOnWorkQueue(requestID: UInt64) {
        let expired: (claimed: Bool, timer: DispatchSourceTimer?) = stateLock.withLock { state in
            guard !state.closing, !state.closed else { return (false, nil) }
            guard var active = state.inFlightStatsRequest, active.requestID == requestID else {
                return (false, nil)
            }
            let timer = active.watchdogTimer
            active.watchdogTimer = nil
            active.dead = true
            state.verificationPending = false
            state.pollPending = false
            state.inFlightStatsRequest = active
            state.statsWatchdogTimeoutCount += 1
            return (true, timer)
        }
        guard expired.claimed else { return }
        expired.timer?.cancel()
        Self.logger.error(
            "Native statistics request watchdog expired: requestID=\(requestID, privacy: .public) timeoutMs=\(Double(self.configuration.statsRequestTimeoutNs) / 1_000_000.0, privacy: .public)"
        )
        _ = authorization.revoke(permanent: true, quiesce: false)
        _ = captureAdapter?.gate.closeAndAdvanceGenerationSynchronously()
        close(reason: .unavailable)
    }

    private func completeNativeStatisticsRequestOnWorkQueue(
        requestID: UInt64,
        snapshot: RTCStatisticsSnapshot?
    ) {
        let currentEpoch = authorization.currentEpoch
        let permanentlyRevoked = authorization.isPermanentlyRevoked

        let finished = stateLock.withLock { state -> (
            collection: StatisticsCollectionToken,
            forFirstAudioFollowUp: Bool,
            isDead: Bool,
            watchdogTimer: DispatchSourceTimer?,
            waiters: [PendingFetchWaiter]
        )? in
            guard let active = state.inFlightStatsRequest, active.requestID == requestID else {
                return nil
            }
            let watchdogTimer = active.watchdogTimer
            state.inFlightStatsRequest = nil
            state.activeNativeStatsRequests = max(0, state.activeNativeStatsRequests - 1)

            let isDead = active.dead
                || active.collection.epoch != currentEpoch
                || state.closing
                || state.closed
                || permanentlyRevoked
            if isDead {
                state.staleEpochDiscardCount += 1
                state.discardedDeadStatsCount += 1
                if !state.closing && !state.closed && !permanentlyRevoked && state.peerConnectionConnected {
                    if active.includesVerification || state.verificationPending {
                        state.verificationPending = true
                    }
                    if active.forFirstAudioFollowUp && !state.firstAudioPacketRetryUsed && state.lastReportedRxPackets == 0 {
                        state.firstAudioPacketFollowUpPending = true
                        state.pollPending = true
                    }
                }
            }
            return (active.collection, active.forFirstAudioFollowUp, isDead, watchdogTimer, active.fetchWaiters)
        }

        guard let finished else { return }
        finished.watchdogTimer?.cancel()

        if finished.isDead {
            // Drain & drop: NEVER feed a dead/invalidated collection into the verification handler.
            for w in finished.waiters {
                w.finish(nil)
            }
            // Only NOW that the dead native request has drained may a fresh request be issued.
            driveStatisticsCollectorOnWorkQueue()
            return
        }

        if let snapshot {
            let remainingCacheNs = recordStatsCacheObservationOnWorkQueue(timestampUs: snapshot.timestampUs)
            let accepted = handleStatisticsResultOnWorkQueue(
                snapshot,
                collection: finished.collection,
                retryIfStale: true
            )
            if finished.forFirstAudioFollowUp && !isClosingOrClosed {
                scheduleFirstAudioPacketRetryIfStillZeroOnWorkQueue(
                    accepted: accepted,
                    remainingCacheNs: remainingCacheNs
                )
            }
            if isClosingOrClosed {
                for w in finished.waiters {
                    notifyOnCloseCompletion {
                        w.finish(nil)
                    }
                }
            } else if accepted {
                for w in finished.waiters {
                    w.finish(snapshot)
                }
            } else {
                for w in finished.waiters {
                    w.finish(nil)
                }
            }
        } else {
            for w in finished.waiters {
                w.finish(nil)
            }
        }

        driveStatisticsCollectorOnWorkQueue()
    }

    private func recordStatsCacheObservationOnWorkQueue(timestampUs: Double) -> UInt64 {
        let nowNs = configuration.monotonicClockNs()
        let lifetimeNs = configuration.statsCacheLifetimeNs
        return stateLock.withLock { state -> UInt64 in
            if let prevTs = state.lastStatsReportTimestampUs,
               let prevOriginNs = state.lastFreshStatsReportMonotonicNs,
               prevTs == timestampUs {
                let (expiry, overflow) = prevOriginNs.addingReportingOverflow(lifetimeNs)
                let cacheExpiryNs = overflow ? UInt64.max : expiry
                if nowNs < cacheExpiryNs {
                    return cacheExpiryNs - nowNs
                }
            }
            state.lastStatsReportTimestampUs = timestampUs
            state.lastFreshStatsReportMonotonicNs = nowNs
            return lifetimeNs
        }
    }

    /// If the collection triggered by `didReceiveFirstPacketFor(.audio)` produced zero verified
    /// packets (e.g. due to WebRTC's 50 ms stats cache), schedules ONE fresh collection right after
    /// the cache lifetime while retaining all existing boundary authorization checks.
    private func scheduleFirstAudioPacketRetryIfStillZeroOnWorkQueue(
        accepted: Bool,
        remainingCacheNs: UInt64
    ) {
        let action = stateLock.withLock { state -> (schedule: Bool, waitNs: UInt64) in
            guard !state.closing, !state.closed, state.peerConnectionConnected,
                  state.lastReportedRxPackets == 0 else {
                state.firstAudioPacketFollowUpPending = false
                return (false, 0)
            }
            if !accepted && state.freshnessRetryTimer != nil {
                if !state.firstAudioPacketRetryUsed {
                    state.firstAudioPacketFollowUpPending = true
                }
                return (false, 0)
            }
            guard configuration.retryFirstAudioPacketAfterCacheLifetime,
                  !state.firstAudioPacketRetryUsed,
                  state.firstAudioPacketRetryTimer == nil else {
                return (false, 0)
            }
            state.firstAudioPacketRetryUsed = true
            state.firstAudioPacketFollowUpPending = false
            return (true, remainingCacheNs)
        }
        guard action.schedule else { return }

        let delayNs: Int
        if let overrideMs = configuration.testingFreshnessRetryDelayMs {
            delayNs = max(1, overrideMs) * 1_000_000
        } else {
            let waitNs = max(action.waitNs, authorization.remainingFreshnessWaitNs())
            let clamped = min(UInt64(1_000_000_000), max(UInt64(1_000_000), waitNs &+ 1_000_000))
            delayNs = Int(clamped)
        }

        stateLock.withLock { state in
            guard !state.closing, !state.closed, state.peerConnectionConnected,
                  state.lastReportedRxPackets == 0, state.firstAudioPacketRetryTimer == nil else {
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: workQueue)
            timer.schedule(deadline: .now() + .nanoseconds(delayNs), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                guard let self, !self.isClosingOrClosed else { return }
                let (staleTimer, shouldDrive) = self.stateLock.withLock { state -> (DispatchSourceTimer?, Bool) in
                    let t = state.firstAudioPacketRetryTimer
                    state.firstAudioPacketRetryTimer = nil
                    guard !state.closing, !state.closed, state.peerConnectionConnected,
                          state.lastReportedRxPackets == 0 else {
                        return (t, false)
                    }
                    state.pollPending = true
                    if !self.authorization.isBoundaryVerified {
                        state.verificationPending = true
                    }
                    return (t, true)
                }
                staleTimer?.cancel()
                if shouldDrive {
                    self.driveStatisticsCollectorOnWorkQueue()
                }
            }
            state.firstAudioPacketRetryTimer = timer
            timer.resume()
        }
    }

    private func candidatePairPolicyLocked(_ state: State) -> CandidatePairPolicy {
        CandidatePairPolicy(
            role: role,
            boundary: boundary,
            expectedLocalPorts: Set(state.localValidatedSDP?.bundleCandidatePorts ?? []),
            expectedRemotePorts: Set(state.remoteValidatedSDP?.bundleCandidatePorts ?? [])
        )
    }

    /// Single unified statistics handler serialized on `workQueue` for EVERY statistics source
    /// (verification, periodic polling, first-audio-packet poll, and public `fetchStatistics()`).
    ///
    /// Exact order enforced:
    /// 1. Epoch check (`collection.epoch == authorization.currentEpoch`): discards outstanding collections.
    /// 2. Monotonic cache-lifetime check (`collection.requestedAtMonotonicNs > authorization.freshnessDeadlineNs`):
    ///    never reads wall-clock time (`snapshot.timestampUs`), immune to clock jumps in either direction.
    /// 3. Boundary check (selected pair policy, remote certificate SHA-256, interface index, ICE/DTLS/answer):
    ///    mismatch revokes and closes immediately before any packet progress can be published.
    /// 4. Publish statistics snapshot, packet progress (`.packets(rx)`), and measured codec LAST.
    @discardableResult
    private func handleStatisticsResultOnWorkQueue(
        _ snapshot: RTCStatisticsSnapshot,
        collection: StatisticsCollectionToken,
        retryIfStale: Bool
    ) -> Bool {
        guard !isClosingOrClosed else { return false }
        // 1. Discard outstanding statistics collections from any earlier epoch BEFORE mutating readiness or publishing packets.
        guard !authorization.isRevocationDraining, !authorization.hasPendingWorkQueueRevocation else {
            return false
        }
        guard authorization.currentEpoch == collection.epoch else {
            stateLock.withLock { $0.staleEpochDiscardCount += 1 }
            return false
        }

        // 2. Monotonic freshness barrier: only a collection requested strictly after the statistics
        //    cache lifetime has passed on the monotonic clock can count (zero dependence on wall clock).
        guard collection.requestedAtMonotonicNs > authorization.freshnessDeadlineNs else {
            stateLock.withLock { $0.staleCacheRejectCount += 1 }
            if retryIfStale {
                scheduleFreshnessRetryOnWorkQueue(waitNs: authorization.remainingFreshnessWaitNs())
            }
            return false
        }
        cancelFreshnessRetryOnWorkQueue()

        let transport = snapshot.transport
        let statsDTLS = transport?.isDTLSConnected ?? false
        let statsPair = transport?.selectedPair
        let statsRemoteFP = transport?.remoteCertificateFingerprint
        let statsICEConnected = transport?.isICEConnected ?? false

        // Keep delegate ICE readiness (`state.iceConnected`) strictly independent of statistics.
        let current = stateLock.withLock { state -> (
            hasAppliedAnswer: Bool,
            delegateICEConnected: Bool,
            peerConnConnected: Bool,
            expectedRemoteFP: String?,
            policy: CandidatePairPolicy,
            lastAuthorizedPair: (epoch: UInt64, key: AuthorizedPairKey)?
        ) in
            state.statsDTLSConnected = statsDTLS
            state.dtlsConnected = statsDTLS && state.peerConnectionConnected
            state.observedPairFromStats = statsPair
            if let statsRemoteFP {
                state.statsRemoteFingerprint = statsRemoteFP
            }
            return (
                state.hasAppliedAnswer,
                state.iceConnected,
                state.peerConnectionConnected,
                state.remoteValidatedSDP?.sha256Fingerprint,
                self.candidatePairPolicyLocked(state),
                state.lastAuthorizedPair
            )
        }

        let dtlsConnected = statsDTLS && current.peerConnConnected

        // 3a. Confirmed selected-pair mismatch -> revoke and close immediately (NEVER publish packets).
        if let pair = statsPair, pair.violates(policy: current.policy) {
            emitObservedMismatchTransport(pair: pair)
            recordBoundaryViolationAndClose()
            return false
        }

        // 3b. Remote DTLS certificate SHA-256 mismatch -> revoke and close immediately (NEVER publish packets).
        if let observedFP = statsRemoteFP, let expectedFP = current.expectedRemoteFP, observedFP != expectedFP {
            recordBoundaryViolationAndClose()
            return false
        }

        // 3c. Require all positive boundary verification evidence before opening audio authorization or publishing packets.
        // Note: During steady-state playback, libwebrtc sends periodic RFC 7675 ICE consent-freshness STUN pings on
        // the already-verified, nominated selected candidate pair, momentarily reporting `state == "in-progress"`
        // while `iceState` remains connected/completed and `dtlsState` remains connected. Initial authorization
        // (and any post-revocation re-authorization) strictly requires `state == "succeeded"`.
        let pairAuthorized: Bool
        if let pair = statsPair {
            if pair.isAuthorized(for: current.policy) {
                pairAuthorized = true
            } else if authorization.isBoundaryVerified,
                      pair.state == "in-progress",
                      pair.nominated == true,
                      !current.policy.expectedLocalPorts.isEmpty,
                      !current.policy.expectedRemotePorts.isEmpty,
                      !pair.violates(policy: current.policy),
                      let prior = current.lastAuthorizedPair,
                      prior.epoch == collection.epoch,
                      prior.key == AuthorizedPairKey(pair) {
                pairAuthorized = true
            } else {
                pairAuthorized = false
            }
        } else {
            pairAuthorized = false
        }

        guard current.hasAppliedAnswer,
              statsICEConnected,
              current.delegateICEConnected,
              dtlsConnected,
              let pair = statsPair,
              pairAuthorized else {
            dropVerificationOnUncertainty()
            return false
        }

        // 3d. Local interface index mismatch -> revoke and close immediately (NEVER publish packets).
        guard configuration.interfaceChecker.verify(
            localAddress: boundary.localAddress,
            interfaceIndex: boundary.localInterfaceIndex
        ) else {
            emitObservedMismatchTransport(pair: pair)
            recordBoundaryViolationAndClose()
            return false
        }

        // 3e. Positive remote certificate fingerprint match required.
        guard let expectedFP = current.expectedRemoteFP,
              let observedFP = statsRemoteFP,
              observedFP == expectedFP else {
            dropVerificationOnUncertainty()
            return false
        }

        // 3f. Commit authorization atomically on `workQueue` against exact monotonic epoch & collection token!
        let commit = authorization.tryAuthorizeOnWorkQueue(collection: collection)
        switch commit {
        case .authorized(let newlyVerified, let opened):
            let verifiedKey = (pair.isSucceeded && pair.nominated) ? AuthorizedPairKey(pair) : nil
            let shouldEmitReady = stateLock.withLock { state -> Bool in
                state.dtlsConnected = true
                if let verifiedKey {
                    state.lastAuthorizedPair = (epoch: collection.epoch, key: verifiedKey)
                }
                guard newlyVerified || !state.publishedSelectedReady else { return false }
                state.publishedSelectedReady = true
                if collection.epoch > state.publishedReadinessEpoch {
                    state.publishedReadinessEpoch = collection.epoch
                }
                return true
            }
            if opened {
                testingOnMilestone?(.audioGateOpened, DispatchTime.now().uptimeNanoseconds)
            }
            if shouldEmitReady {
                testingOnMilestone?(.boundaryVerified, DispatchTime.now().uptimeNanoseconds)
                emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
            }
        case .staleCache(let waitNs):
            stateLock.withLock { $0.staleCacheRejectCount += 1 }
            if retryIfStale {
                scheduleFreshnessRetryOnWorkQueue(waitNs: waitNs)
            }
            return false
        case .staleEpoch:
            stateLock.withLock { $0.staleEpochDiscardCount += 1 }
            return false
        case .permanentlyClosed:
            return false
        }

        // 4. Publish statistics snapshot, packet progress, and measured codec LAST (only after boundary & auth passed!).
        publishVerifiedStatisticsOnWorkQueue(snapshot)
        return true
    }

    private func emitObservedMismatchTransport(pair: SelectedCandidatePairSnapshot) {
        let wrongBoundary = LinkBoundary(
            local: pair.localAddress,
            remote: pair.remoteAddress.isEmpty ? "redacted-ip.invalid" : pair.remoteAddress,
            index: SystemBoundaryInterfaceChecker.interfaceIndex(forIPv4: pair.localAddress) ?? 0
        )
        let (ice, dtls) = stateLock.withLock { ($0.iceConnected, $0.dtlsConnected) }
        emit(.transport(iceConnected: ice, dtlsConnected: dtls, selected: wrongBoundary))
    }

    private func recordBoundaryViolationAndClose() {
        _ = authorization.revoke(permanent: true, quiesce: false)
        _ = captureAdapter?.gate.closeAndAdvanceGenerationSynchronously()
        invalidateOutstandingStatisticsCollector()
        stateLock.withLock { state in
            state.boundaryViolationCount += 1
        }
        close(reason: .boundaryViolation)
    }

    // MARK: - Stats polling, rx packet counting, and negotiated codec readback

    private func startStatsPollingIfNeeded() {
        let intervalMs = configuration.statsPollIntervalMs
        guard intervalMs > 0 else { return }

        stateLock.withLock { state in
            guard !state.closing, !state.closed, state.statsTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: workQueue)
            timer.schedule(
                deadline: .now() + .milliseconds(intervalMs),
                repeating: .milliseconds(intervalMs),
                leeway: .milliseconds(25)
            )
            timer.setEventHandler { [weak self] in
                self?.pollStatsOnceOnWorkQueue()
            }
            state.statsTimer = timer
            timer.resume()
        }
    }

    private func pollStatsOnceOnWorkQueue() {
        guard !isClosingOrClosed else { return }
        let shouldDrive = stateLock.withLock { state -> Bool in
            guard !state.closing, !state.closed, state.peerConnectionConnected else { return false }
            state.pollPending = true
            return true
        }
        if shouldDrive {
            driveStatisticsCollectorOnWorkQueue()
        }
    }

    private func publishVerifiedStatisticsOnWorkQueue(_ snapshot: RTCStatisticsSnapshot) {
        let updates = stateLock.withLock { state -> (
            newRxPackets: UInt64?,
            firstPositivePackets: Bool,
            firstAudioRetryTimerToCancel: DispatchSourceTimer?,
            codecToLog: NegotiatedAudioCodec?
        ) in
            guard !state.closing, !state.closed else { return (nil, false, nil, nil) }
            state.lastStatistics = snapshot
            if state.mediaRateBaseline == nil {
                let hasMedia = (snapshot.inboundAudio?.packetsReceived ?? 0) >= 5
                    || (snapshot.outboundAudio?.packetsSent ?? 0) >= 5
                if hasMedia {
                    state.mediaRateBaseline = snapshot
                }
            }
            if let codec = snapshot.negotiatedCodec {
                state.lastNegotiatedCodec = codec
            }

            var newRx: UInt64?
            var firstPositive = false
            var retryTimerToCancel: DispatchSourceTimer?
            if let inbound = snapshot.inboundAudio, inbound.packetsReceived > state.lastReportedRxPackets {
                firstPositive = (state.lastReportedRxPackets == 0)
                state.lastReportedRxPackets = inbound.packetsReceived
                newRx = inbound.packetsReceived
                state.firstAudioPacketFollowUpPending = false
                retryTimerToCancel = state.firstAudioPacketRetryTimer
                state.firstAudioPacketRetryTimer = nil
            }

            var codecToLog: NegotiatedAudioCodec?
            if !state.loggedNegotiatedCodec,
               let codec = snapshot.negotiatedCodec,
               codec.hasMeasuredMedia,
               (snapshot.transport?.isDTLSConnected == true || authorization.isBoundaryVerified) {
                state.loggedNegotiatedCodec = true
                codecToLog = codec
            }
            return (newRx, firstPositive, retryTimerToCancel, codecToLog)
        }

        updates.firstAudioRetryTimerToCancel?.cancel()
        if updates.firstPositivePackets {
            testingOnMilestone?(.firstPositivePackets, DispatchTime.now().uptimeNanoseconds)
        }
        if let rx = updates.newRxPackets {
            emit(.packets(rx))
        }
        if let codec = updates.codecToLog {
            // Log negotiated codec, packet time, and bitrate (never SDP, keys, tags, or audio).
            let summary = codec.diagnosticSummary
            Self.logger.info("Negotiated audio: \(summary, privacy: .public)")
            configuration.onNegotiatedCodecLogged?(codec)
        }
    }

    // MARK: - Async WebRTC wrappers

    private func createOffer(on pc: LKRTCPeerConnection) async -> Result<String, SignalFailure> {
        await withCheckedContinuation { continuation in
            let resumed = RTAtomicInt32(0)
            pc.offer(for: RTCFactoryConfig.makeEmptyConstraints()) { [weak self] desc, error in
                guard resumed.compareExchange(expected: 0, desired: 1) else { return }
                guard let self, !self.isClosingOrClosed else {
                    continuation.resume(returning: .failure(.cancelled))
                    return
                }
                if error != nil || desc == nil {
                    continuation.resume(returning: .failure(.internalError))
                } else if let desc {
                    continuation.resume(returning: .success(desc.sdp))
                }
            }
        }
    }

    private func createAnswer(on pc: LKRTCPeerConnection) async -> Result<String, SignalFailure> {
        await withCheckedContinuation { continuation in
            let resumed = RTAtomicInt32(0)
            pc.answer(for: RTCFactoryConfig.makeEmptyConstraints()) { [weak self] desc, error in
                guard resumed.compareExchange(expected: 0, desired: 1) else { return }
                guard let self, !self.isClosingOrClosed else {
                    continuation.resume(returning: .failure(.cancelled))
                    return
                }
                if error != nil || desc == nil {
                    continuation.resume(returning: .failure(.internalError))
                } else if let desc {
                    continuation.resume(returning: .success(desc.sdp))
                }
            }
        }
    }

    private func setRemoteDescription(
        on pc: LKRTCPeerConnection,
        description: LKRTCSessionDescription
    ) async -> Result<Void, SignalFailure> {
        let opID = UInt64(bitPattern: remoteDescOpCounter.addAndFetch(1))
        return await withCheckedContinuation { continuation in
            let resumed = RTAtomicInt32(0)
            let finish: @Sendable (Result<Void, SignalFailure>) -> Void = { result in
                guard resumed.compareExchange(expected: 0, desired: 1) else { return }
                continuation.resume(returning: result)
            }

            let installFailure: SignalFailure? = stateLock.withLock { state in
                guard !state.closing, !state.closed else { return .cancelled }
                guard state.remoteDescriptionWaiter == nil else { return .busy }
                state.remoteDescriptionWaiter = RemoteDescriptionWaiter(
                    operationID: opID,
                    completed: false,
                    onComplete: finish
                )
                return nil
            }
            if let installFailure {
                finish(.failure(installFailure))
                return
            }

            let handleNativeCompletion: @Sendable ((any Error)?) -> Void = { [weak self] error in
                guard let self else {
                    finish(.failure(.cancelled))
                    return
                }
                let hasError = (error != nil)
                self.workQueue.async { [weak self] in
                    guard let self else {
                        finish(.failure(.cancelled))
                        return
                    }
                    let waiter = self.stateLock.withLock { state -> RemoteDescriptionWaiter? in
                        guard var w = state.remoteDescriptionWaiter, !w.completed, w.operationID == opID else {
                            return nil
                        }
                        w.completed = true
                        state.remoteDescriptionWaiter = nil
                        return w
                    }
                    guard let waiter else {
                        // Cancellation already won while the native operation was outstanding; drop late completion.
                        return
                    }
                    if hasError {
                        waiter.onComplete(.failure(.malformed))
                    } else {
                        waiter.onComplete(.success(()))
                    }
                }
            }

            if let overrideOperation = self.testingSetRemoteDescriptionOperation {
                overrideOperation(description.type, description.sdp, handleNativeCompletion)
            } else {
                pc.setRemoteDescription(description, completionHandler: handleNativeCompletion)
            }
        }
    }

    private func setLocalDescriptionAndGatherFully(
        pc: LKRTCPeerConnection,
        description: LKRTCSessionDescription
    ) async -> Result<Double, SignalFailure> {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let opID = UInt64(bitPattern: gatherOpCounter.addAndFetch(1))

        return await withCheckedContinuation { continuation in
            let resumed = RTAtomicInt32(0)
            let finish: @Sendable (Result<Double, SignalFailure>) -> Void = { result in
                guard resumed.compareExchange(expected: 0, desired: 1) else { return }
                continuation.resume(returning: result)
            }

            let timeoutMs = Int(configuration.gatherTimeoutSeconds * 1000.0)
            let installFailure: SignalFailure? = stateLock.withLock { state in
                guard !state.closing, !state.closed else { return .cancelled }
                // Never overwrite an occupied waiter.
                guard state.gatherWaiter == nil else { return .busy }
                let timeoutTimer = DispatchSource.makeTimerSource(queue: workQueue)
                timeoutTimer.schedule(deadline: .now() + .milliseconds(timeoutMs))
                timeoutTimer.setEventHandler { [weak self] in
                    guard let self else {
                        finish(.failure(.cancelled))
                        return
                    }
                    let waiter = self.stateLock.withLock { state -> GatherWaiter? in
                        guard var w = state.gatherWaiter, !w.completed, w.operationID == opID else { return nil }
                        w.completed = true
                        state.gatherWaiter = nil
                        return w
                    }
                    waiter?.timeoutTimer?.cancel()
                    waiter?.onComplete(.failure(.timeout))
                }
                state.gatherWaiter = GatherWaiter(
                    operationID: opID,
                    startUptimeNs: startNs,
                    timeoutTimer: timeoutTimer,
                    completed: false,
                    onComplete: finish
                )
                timeoutTimer.resume()
                return nil
            }
            if let installFailure {
                finish(.failure(installFailure))
                return
            }

            let pcBox = RTUncheckedSendable(pc)
            pc.setLocalDescription(description) { [weak self] error in
                guard let self else {
                    finish(.failure(.cancelled))
                    return
                }
                if error != nil || self.isClosingOrClosed {
                    let waiter = self.stateLock.withLock { state -> GatherWaiter? in
                        guard var w = state.gatherWaiter, !w.completed, w.operationID == opID else { return nil }
                        w.completed = true
                        state.gatherWaiter = nil
                        return w
                    }
                    waiter?.timeoutTimer?.cancel()
                    waiter?.onComplete(.failure(self.isClosingOrClosed ? .cancelled : .internalError))
                    return
                }

                // Check if gathering already reached `.complete` before setLocalDescription's completion ran.
                let alreadyComplete = (pcBox.value.iceGatheringState == .complete)
                if alreadyComplete {
                    self.enqueueIceGatheringStateChange(.complete, operationID: opID)
                }
            }
        }
    }

    // MARK: - Codec & RTP configuration helpers

    private static func applyOpusOnlyCodecPreferences(
        factory: LKRTCPeerConnectionFactory,
        transceiver: LKRTCRtpTransceiver,
        isSender: Bool
    ) {
        let capabilities = isSender
            ? factory.rtpSenderCapabilities(forKind: kLKRTCMediaStreamTrackKindAudio)
            : factory.rtpReceiverCapabilities(forKind: kLKRTCMediaStreamTrackKindAudio)

        // Prefer Opus, exclude RED.
        let opusCodecs = capabilities.codecs.filter { $0.name.lowercased() == "opus" }
        guard !opusCodecs.isEmpty else { return }
        try? transceiver.setCodecPreferences(opusCodecs, error: ())
    }

    private static func configureSenderEncodingParameters(
        sender: LKRTCRtpSender,
        opus: OpusConfiguration
    ) {
        let params = sender.parameters
        if !params.encodings.isEmpty {
            for encoding in params.encodings {
                encoding.maxBitrateBps = NSNumber(value: opus.bitrateBps)
                encoding.adaptiveAudioPacketTime = false
            }
            sender.parameters = params
        }
    }

    private static func sequenceNumber(of control: Control) -> UInt64 {
        switch control {
        case .state(let seq, _, _, _): return seq
        case .health(let seq, _, _, _, _): return seq
        case .bye(let seq, _): return seq
        case .ping(let seq, _): return seq
        case .pong(let seq, _): return seq
        }
    }

    private func emit(_ event: LinkEvent, preserveOnRemoteClose: Bool = false) {
        guard !isClosingOrClosed else { return }
        let handler = stateLock.withLock { state -> (@Sendable (LinkEvent) -> Void)? in
            guard !state.closing, !state.closed else { return nil }
            return state.onEvent
        }
        guard let handler else { return }
        eventQueue.async { [weak self] in
            guard let self else { return }
            if preserveOnRemoteClose {
                guard self.suppressQueuedControlEventsAtomic.load() == 0 else { return }
            } else {
                guard !self.isClosingOrClosed else { return }
            }
            handler(event)
        }
    }
}
