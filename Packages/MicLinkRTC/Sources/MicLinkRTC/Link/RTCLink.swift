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
    case pairSelected
    case dtlsConnected
    case boundaryVerified
    case ctlOpen
    case firstAudioRtpReceived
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
    /// Optional override for freshness-retry timer delay in deterministic fake-clock tests (ms).
    internal var testingFreshnessRetryDelayMs: Int? = nil
    /// Optional injectable statistics provider for deterministic tests (nil uses real `pc.statistics`).
    internal var testingStatsProvider: (@Sendable () -> RTCStatisticsSnapshot?)? = nil
    /// Internal peer/WebRTC tuning options (defaults to production settings).
    internal var peerTuning: RTCFactoryConfig.PeerTuningOptions = .production
    /// When `true` (default), receiver Answer sets `a=setup:passive`
    /// (whenever the remote Offer specifies `a=setup:actpass`) so the sender (iPad) acts as DTLS
    /// client and starts DTLS on its first STUN Binding Request.
    internal var receiverPassiveDTLSRole: Bool = true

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
        activeOwner()?.enqueueDataChannelStateChange(dataChannel.readyState)
    }

    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        activeOwner()?.enqueueDataChannelMessage(data: buffer.data, isBinary: buffer.isBinary)
    }

    // MARK: - LKRTCRtpReceiverDelegate

    func rtpReceiver(_ rtpReceiver: LKRTCRtpReceiver, didReceiveFirstPacketFor mediaType: LKRTCRtpMediaType) {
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
        var verificationInFlight: Bool = false
        var verificationPending: Bool = false
        var statsFetchInFlight: Bool = false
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
            localChannel.delegate = proxy
            let initialState = localChannel.readyState
            if initialState == .open || initialState == .closed {
                enqueueDataChannelStateChange(initialState)
            }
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
        let setResult = await setRemoteDescription(on: pc, description: remoteDesc, testingPhase: .applyingAnswer)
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
        testingOnMilestone?(.remoteDescriptionSet, DispatchTime.now().uptimeNanoseconds)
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
        authorization.testingHookBeforeApplyExternalGate?(seq, open)
        if !open {
            _ = authorization.waitForAdmittedDeliveriesToEnd()
        }
        onWorkQueueSync {
            let applied = authorization.applyExternalGateOnWorkQueue(
                sequence: seq,
                open: open,
                entryEpoch: entryEpoch
            )
            if applied && open && !authorization.isBoundaryVerified && stateLock.withLock({ !$0.closing && !$0.closed && $0.peerConnectionConnected }) {
                scheduleBoundaryVerification()
            }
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
            close(reason: .unavailable)
            return false
        }

        let buffer = LKRTCDataBuffer(data: payload, isBinary: false)
        let ok = channel.sendData(buffer)
        if !ok {
            close(reason: .unavailable)
        }
        return ok
    }

    /// Re-verifies the local interface index and live selected candidate pair / DTLS state.
    /// Synchronously revokes authorization (recording a freshness barrier and advancing generation)
    /// before returning, discarding any cached or in-flight statistics from at or before revocation,
    /// and closes the link on mismatch.
    public func recheckBoundary() {
        guard !isClosingOrClosed else { return }
        let inv = authorization.revoke()
        workQueue.async { [weak self] in
            self?.performBoundaryRecheckOnWorkQueue(
                expectedEpoch: inv.epoch,
                wasVerifiedBeforeInvalidation: inv.wasVerified
            )
        }
    }

    /// Immediately gates and closes this link due to external boundary/interface loss.
    public func invalidateBoundary() {
        recordBoundaryViolationAndClose()
    }

    /// Fetches a fresh WebRTC statistics snapshot asynchronously.
    /// Routes the result through the exact same serialized `workQueue` epoch -> monotonic cache-lifetime ->
    /// boundary -> packet-progress pipeline as periodic polling and verification: returns `nil` whenever
    /// the verification handler rejects the snapshot (stale epoch, pre-cache-expiry, unverified/uncertainty,
    /// or confirmed mismatch closing the link).
    public func fetchStatistics() async -> RTCStatisticsSnapshot? {
        guard !isClosingOrClosed else { return nil }
        let collection = authorization.beginStatisticsCollection()
        guard collection.isEligibleForFreshness else {
            let connected = stateLock.withLock { state -> Bool in
                guard !state.closing, !state.closed, state.peerConnectionConnected else { return false }
                state.staleCacheRejectCount += 1
                return true
            }
            if connected {
                workQueue.async { [weak self] in
                    self?.scheduleFreshnessRetryOnWorkQueue(waitNs: collection.remainingCacheWaitNs)
                }
            }
            return nil
        }

        return await withCheckedContinuation { continuation in
            let resumed = RTAtomicInt32(0)
            let finish: @Sendable (RTCStatisticsSnapshot?) -> Void = { snapshot in
                guard resumed.compareExchange(expected: 0, desired: 1) else { return }
                continuation.resume(returning: snapshot)
            }
            let dispatched = requestPeerConnectionStatisticsIfConnected(
                useMediaRateBaseline: true,
                deferVerificationIfNotConnected: false
            ) { [weak self] snapshot in
                guard let self, let snapshot else {
                    finish(nil)
                    return
                }
                self.workQueue.async { [weak self] in
                    guard let self else {
                        finish(nil)
                        return
                    }
                    let accepted = self.handleStatisticsResultOnWorkQueue(
                        snapshot,
                        collection: collection,
                        retryIfStale: true
                    )
                    if self.isClosingOrClosed {
                        // Wait asynchronously for shared close completion before returning nil so the
                        // link is already `.closed` when `fetchStatistics()` returns after a mismatch.
                        self.notifyOnCloseCompletion {
                            finish(nil)
                        }
                    } else if accepted {
                        finish(snapshot)
                    } else {
                        finish(nil)
                    }
                }
            }
            if !dispatched {
                finish(nil)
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
        close(reason: reason, emitEvent: true, fromDeinit: false)
    }

    private func close(reason: SignalFailure, emitEvent: Bool, fromDeinit: Bool) {
        // Step 1: Synchronously revoke BOTH audio paths (sender capture AND receiver device playout)
        // and invalidate the WebRTC delegate proxy BEFORE anything else on every caller's thread.
        _ = authorization.revoke(permanent: true, quiesce: false)
        _ = captureAdapter?.gate.closeAndAdvanceGenerationSynchronously()
        let proxyToInvalidate = stateLock.withLock { $0.proxy }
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
                        completionGroup: group
                    )
                }
            } else {
                performTeardown(
                    reason: reason,
                    emitEvent: emitEvent,
                    fromDeinit: fromDeinit,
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
        completionGroup: DispatchGroup
    ) {
        // Re-assert synchronous revocation and wait boundedly on control side for any admitted deliveries.
        _ = authorization.revoke(permanent: true, quiesce: true)
        cancelOutstandingNegotiationWaiters(reason: reason)

        let resources = stateLock.withLockUnchecked { state -> (
            proxy: RTCLinkDelegateProxy?,
            pc: LKRTCPeerConnection?,
            dc: LKRTCDataChannel?,
            factory: LKRTCPeerConnectionFactory?,
            receivers: [LKRTCRtpReceiver],
            statsTimer: DispatchSourceTimer?,
            freshnessRetryTimer: DispatchSourceTimer?,
            closedHandler: (@Sendable (LinkEvent) -> Void)?
        ) in
            state.closing = true
            state.controlChannelOpen = false

            let proxy = state.proxy
            let pc = state.peerConnection
            let dc = state.dataChannel
            let factory = state.factory
            let receivers = state.receiversWithDelegate
            let statsTimer = state.statsTimer
            let freshnessRetryTimer = state.freshnessRetryTimer

            let shouldEmit = emitEvent && !state.closedEventEmitted
            let closedHandler = shouldEmit ? state.onEvent : nil
            if shouldEmit {
                state.closedEventEmitted = true
            }

            state.proxy = nil
            state.peerConnection = nil
            state.audioTrack = nil
            state.dataChannel = nil
            state.factory = nil
            state.receiversWithDelegate = []
            state.statsTimer = nil
            state.freshnessRetryTimer = nil
            state.onEvent = nil

            return (proxy, pc, dc, factory, receivers, statsTimer, freshnessRetryTimer, closedHandler)
        }

        resources.proxy?.invalidate()
        resources.statsTimer?.cancel()
        resources.freshnessRetryTimer?.cancel()

        // Optional testing suspension hook while strictly in `.closing` state (after audio revocation,
        // before resource disposal / completion) to verify concurrent `close()` callers wait.
        testingHookDuringTeardownBeforeFinish?()

        // 2. Permanently close capture gate and synchronously quiesce/detach BOTH audio adapters
        //    BEFORE closing WebRTC PeerConnection.
        gate.closePermanently()
        captureAdapter?.detach()
        playoutAdapter?.detach()

        // 3. Tear down WebRTC objects OFF all locks in safe native order:
        //    delegates nil -> dataChannel close -> peerConnection close -> release PC -> release Factory.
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

    internal func injectDataChannelStateForTesting(_ newState: LKRTCDataChannelState) {
        enqueueDataChannelStateChange(newState)
    }

    internal func injectIncomingDataChannelForTesting(_ channel: LKRTCDataChannel) {
        handleIncomingDataChannelOnSignalingThread(channel)
    }

    internal func blockWorkQueueForTesting(until semaphore: DispatchSemaphore, entered: DispatchSemaphore) {
        workQueue.async {
            entered.signal()
            semaphore.wait()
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

    internal var testingGatherCancellationWins: Int32 {
        gatherCancellationWinCounter.load()
    }

    internal var testingRemoteDescriptionCancellationWins: Int32 {
        remoteDescriptionCancellationWinCounter.load()
    }

    // MARK: - Delegate event routing (never blocks WebRTC signaling/worker threads)

    fileprivate func enqueueIceConnectionStateChange(_ newState: LKRTCIceConnectionState) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected || newState == .completed)
        let inv: (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64, quiesce: RevocationQuiesceResult)? = isConnected
            ? nil
            : authorization.revoke(quiesce: false)
        workQueue.async { [weak self] in
            self?.handleIceConnectionStateOnWorkQueue(newState, invalidation: inv)
        }
    }

    fileprivate func enqueuePeerConnectionStateChange(_ newState: LKRTCPeerConnectionState) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected)
        if isConnected {
            testingOnMilestone?(.dtlsConnected, DispatchTime.now().uptimeNanoseconds)
        }
        let inv: (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64, quiesce: RevocationQuiesceResult)? = isConnected
            ? nil
            : authorization.revoke(quiesce: false)
        workQueue.async { [weak self] in
            self?.handlePeerConnectionStateOnWorkQueue(newState, invalidation: inv)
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
        // without blocking WebRTC's signaling thread; workQueue completes bounded quiescence before
        // declaring the boundary transition complete.
        let inv = authorization.revoke(quiesce: false)
        workQueue.async { [weak self] in
            self?.handleSelectedCandidatePairOnWorkQueue(
                localSDP: localSDP,
                remoteSDP: remoteSDP,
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
        channel.delegate = proxy
        let currentState = channel.readyState
        if currentState == .open || currentState == .closed {
            enqueueDataChannelStateChange(currentState)
        }
    }

    fileprivate func attachReceiverDelegateOnSignalingThread(_ receiver: LKRTCRtpReceiver) {
        guard !isClosingOrClosed else { return }
        let proxy: RTCLinkDelegateProxy? = stateLock.withLockUnchecked { state in
            guard !state.closing, !state.closed, let proxy = state.proxy else { return nil }
            if !state.receiversWithDelegate.contains(where: { $0.isEqual(receiver) }) {
                state.receiversWithDelegate.append(receiver)
            }
            return proxy
        }
        if let proxy {
            receiver.delegate = proxy
        }
    }

    fileprivate func enqueueDataChannelStateChange(_ state: LKRTCDataChannelState) {
        guard !isClosingOrClosed else { return }
        if state == .open {
            testingOnMilestone?(.ctlOpen, DispatchTime.now().uptimeNanoseconds)
        }
        workQueue.async { [weak self] in
            self?.handleDataChannelStateOnWorkQueue(state)
        }
    }

    fileprivate func enqueueDataChannelMessage(data: Data, isBinary: Bool) {
        guard !isClosingOrClosed else { return }
        workQueue.async { [weak self] in
            self?.handleDataChannelMessageOnWorkQueue(data: data, isBinary: isBinary)
        }
    }

    fileprivate func enqueueFirstAudioPacketReceived() {
        guard !isClosingOrClosed else { return }
        testingOnMilestone?(.firstAudioRtpReceived, DispatchTime.now().uptimeNanoseconds)
        workQueue.async { [weak self] in
            self?.pollStatsOnceOnWorkQueue()
        }
    }

    // MARK: - Serialized workQueue handlers

    private func handleIceConnectionStateOnWorkQueue(
        _ newState: LKRTCIceConnectionState,
        invalidation: (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64, quiesce: RevocationQuiesceResult)?
    ) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected || newState == .completed)
        let isCompleted = (newState == .completed)

        if !isConnected {
            // Complete control-side bounded quiescence of already-admitted deliveries BEFORE
            // declaring the boundary transition complete.
            _ = authorization.waitForAdmittedDeliveriesToEnd()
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
            close(reason: .unavailable)
            return
        }

        if !isConnected {
            // Authorization was already revoked synchronously in `enqueueIceConnectionStateChange`.
            if invalidation?.wasVerified == true {
                emit(.transport(iceConnected: false, dtlsConnected: snapshot.dtlsConnected, selected: nil))
            }
        } else if snapshot.peerConnReady {
            scheduleBoundaryVerification()
        }
    }

    private func handlePeerConnectionStateOnWorkQueue(
        _ newState: LKRTCPeerConnectionState,
        invalidation: (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64, quiesce: RevocationQuiesceResult)?
    ) {
        guard !isClosingOrClosed else { return }
        let isConnected = (newState == .connected)

        if !isConnected {
            _ = authorization.waitForAdmittedDeliveriesToEnd()
        }

        let iceConnected = stateLock.withLock { state -> Bool in
            state.peerConnectionConnected = isConnected
            if !isConnected {
                state.dtlsConnected = false
            }
            return state.iceConnected
        }

        if newState == .failed {
            close(reason: .unavailable)
            return
        }

        if !isConnected {
            // Authorization was already revoked synchronously in `enqueuePeerConnectionStateChange`.
            if invalidation?.wasVerified == true {
                emit(.transport(iceConnected: iceConnected, dtlsConnected: false, selected: nil))
            }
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
        wasVerifiedBeforeChange: Bool
    ) {
        guard !isClosingOrClosed else { return }

        // Complete control-side bounded quiescence of already-admitted deliveries BEFORE
        // declaring the pair-change boundary transition complete.
        _ = authorization.waitForAdmittedDeliveriesToEnd()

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

        if wasVerifiedBeforeChange {
            emit(.transport(iceConnected: snapshot.iceConnected, dtlsConnected: snapshot.dtlsConnected, selected: nil))
        }

        if pair.violates(policy: snapshot.policy) {
            // Zero grace period: any confirmed selected candidate pair
            // violating the role-specific boundary policy immediately gates, counts, and closes the link.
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

        // Pair matches boundary so far; once DTLS is connected, re-verify via stats at the new generation.
        if snapshot.peerConnConnected || snapshot.wasVerified {
            scheduleBoundaryVerification()
        }
    }

    private func handleDataChannelStateOnWorkQueue(_ newState: LKRTCDataChannelState) {
        guard !isClosingOrClosed else { return }
        switch newState {
        case .open:
            let newlyOpened = stateLock.withLock { state -> Bool in
                guard !state.controlChannelOpen else { return false }
                state.controlChannelOpen = true
                return true
            }
            if newlyOpened {
                emit(.channelOpen)
            }
        case .closed:
            stateLock.withLock { state in
                state.controlChannelOpen = false
            }
            // Close on every terminal channel closure, regardless of whether `.open` was reached.
            close(reason: .unavailable)
        default:
            break
        }
    }

    private func handleDataChannelMessageOnWorkQueue(data: Data, isBinary: Bool) {
        guard !isClosingOrClosed else { return }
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

        // Drop stale sequence numbers
        let seq = Self.sequenceNumber(of: decoded)
        let shouldDeliver = stateLock.withLock { state -> Bool in
            if seq <= state.lastSeenControlSeq {
                return false
            }
            state.lastSeenControlSeq = seq
            return true
        }
        guard shouldDeliver else { return }

        emit(.control(decoded))
    }

    // MARK: - Boundary verification engine

    private func dropVerificationOnUncertainty() {
        let inv = authorization.revoke()
        let transportState = stateLock.withLock { state -> (ice: Bool, dtls: Bool) in
            (state.iceConnected, state.dtlsConnected)
        }
        if inv.wasVerified {
            emit(.transport(iceConnected: transportState.ice, dtlsConnected: transportState.dtls, selected: nil))
        }
    }

    private func performBoundaryRecheckOnWorkQueue(
        expectedEpoch: UInt64,
        wasVerifiedBeforeInvalidation: Bool
    ) {
        guard !isClosingOrClosed else { return }
        if wasVerifiedBeforeInvalidation {
            let transportState = stateLock.withLock { ($0.iceConnected, $0.dtlsConnected) }
            emit(.transport(iceConnected: transportState.0, dtlsConnected: transportState.1, selected: nil))
        }
        // Immediately check local interface index first!
        guard configuration.interfaceChecker.verify(
            localAddress: boundary.localAddress,
            interfaceIndex: boundary.localInterfaceIndex
        ) else {
            recordBoundaryViolationAndClose()
            return
        }
        // Authorization was already revoked synchronously in `recheckBoundary()`.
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

    /// Central gateway enforcing the connected prerequisite for EVERY `pc.statistics` call.
    /// Querying M150 before DTLS connects can permanently cache an absent remote certificate.
    @discardableResult
    private func requestPeerConnectionStatisticsIfConnected(
        useMediaRateBaseline: Bool,
        deferVerificationIfNotConnected: Bool,
        onResult: @escaping @Sendable (RTCStatisticsSnapshot?) -> Void
    ) -> Bool {
        guard !isClosingOrClosed else { return false }
        if let testingProvider = configuration.testingStatsProvider {
            let allowed = stateLock.withLock { state -> Bool in
                guard !state.closing, !state.closed else { return false }
                guard state.peerConnectionConnected else {
                    if deferVerificationIfNotConnected {
                        state.verificationPending = true
                    }
                    return false
                }
                state.statisticsQueryCount += 1
                return true
            }
            guard allowed else { return false }
            let snap = testingProvider()
            DispatchQueue.global(qos: .userInitiated).async {
                onResult(snap)
            }
            return true
        }

        let target = stateLock.withLockUnchecked { state -> (
            pc: LKRTCPeerConnection,
            proxy: RTCLinkDelegateProxy,
            previous: RTCStatisticsSnapshot?,
            ptimeMs: Int
        )? in
            guard !state.closing, !state.closed else { return nil }
            guard state.peerConnectionConnected else {
                if deferVerificationIfNotConnected {
                    state.verificationPending = true
                }
                return nil
            }
            guard let pc = state.peerConnection, let proxy = state.proxy, !proxy.isInvalidated else {
                return nil
            }
            state.statisticsQueryCount += 1
            let baseline = useMediaRateBaseline
                ? (state.mediaRateBaseline ?? state.lastStatistics)
                : state.lastStatistics
            return (pc, proxy, baseline, configuration.opus.ptimeMs)
        }

        guard let target else { return false }
        let (pc, proxy, previous, ptimeMs) = target

        pc.statistics { report in
            guard !proxy.isInvalidated else {
                onResult(nil)
                return
            }
            let snapshot = RTCStatisticsParser.parse(
                report: report,
                previous: previous,
                negotiatedPtimeMs: ptimeMs
            )
            onResult(snapshot)
        }
        return true
    }

    private func scheduleBoundaryVerification() {
        guard !isClosingOrClosed else { return }
        let canDispatch = stateLock.withLock { state -> Bool in
            guard !state.closing, !state.closed else { return false }
            guard state.peerConnectionConnected else {
                // Defer verification until `PeerConnectionState == .connected` arrives.
                state.verificationPending = true
                return false
            }
            if state.verificationInFlight {
                state.verificationPending = true
                return false
            }
            state.verificationInFlight = true
            state.verificationPending = false
            return true
        }
        guard canDispatch else { return }

        let collection = authorization.beginStatisticsCollection()
        guard collection.isEligibleForFreshness else {
            // Do not query WebRTC's cached statistics before the monotonic cache lifetime passes;
            // schedule one wakeup strictly after `freshnessDeadlineNs`.
            stateLock.withLock { $0.verificationInFlight = false }
            workQueue.async { [weak self] in
                self?.scheduleFreshnessRetryOnWorkQueue(waitNs: collection.remainingCacheWaitNs)
            }
            return
        }

        let dispatched = requestPeerConnectionStatisticsIfConnected(
            useMediaRateBaseline: false,
            deferVerificationIfNotConnected: true
        ) { [weak self] snapshot in
            guard let self else { return }
            self.workQueue.async { [weak self] in
                guard let self, !self.isClosingOrClosed else { return }
                let isCurrentEpoch = (self.authorization.currentEpoch == collection.epoch)
                if let snapshot {
                    _ = self.handleStatisticsResultOnWorkQueue(
                        snapshot,
                        collection: collection,
                        retryIfStale: true
                    )
                }
                let runAgain = self.stateLock.withLock { state -> Bool in
                    state.verificationInFlight = false
                    if state.closing || state.closed { return false }
                    if (state.verificationPending || !isCurrentEpoch) && state.peerConnectionConnected {
                        state.verificationPending = false
                        return true
                    }
                    return false
                }
                if runAgain {
                    self.scheduleBoundaryVerification()
                }
            }
        }
        if !dispatched {
            stateLock.withLock { $0.verificationInFlight = false }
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
        case .authorized(let newlyVerified, _):
            let verifiedKey = pair.isSucceeded ? AuthorizedPairKey(pair) : nil
            stateLock.withLock { state in
                state.dtlsConnected = true
                if let verifiedKey {
                    state.lastAuthorizedPair = (epoch: collection.epoch, key: verifiedKey)
                }
            }
            if newlyVerified {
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
        gate.closePermanently()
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
        let shouldRun = stateLock.withLock { state -> Bool in
            guard !state.closing, !state.closed, state.peerConnectionConnected, !state.statsFetchInFlight else { return false }
            state.statsFetchInFlight = true
            return true
        }
        guard shouldRun else { return }

        let collection = authorization.beginStatisticsCollection()
        guard collection.isEligibleForFreshness else {
            stateLock.withLock { state in
                state.statsFetchInFlight = false
                state.staleCacheRejectCount += 1
            }
            scheduleFreshnessRetryOnWorkQueue(waitNs: collection.remainingCacheWaitNs)
            return
        }

        let dispatched = requestPeerConnectionStatisticsIfConnected(
            useMediaRateBaseline: true,
            deferVerificationIfNotConnected: false
        ) { [weak self] snapshot in
            guard let self else { return }
            self.workQueue.async { [weak self] in
                guard let self, !self.isClosingOrClosed else { return }
                self.stateLock.withLock { $0.statsFetchInFlight = false }
                guard let snapshot else { return }
                _ = self.handleStatisticsResultOnWorkQueue(
                    snapshot,
                    collection: collection,
                    retryIfStale: true
                )
            }
        }
        if !dispatched {
            stateLock.withLock { $0.statsFetchInFlight = false }
        }
    }

    private func publishVerifiedStatisticsOnWorkQueue(_ snapshot: RTCStatisticsSnapshot) {
        let updates = stateLock.withLock { state -> (
            newRxPackets: UInt64?,
            codecToLog: NegotiatedAudioCodec?
        ) in
            guard !state.closing, !state.closed else { return (nil, nil) }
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
            if let inbound = snapshot.inboundAudio, inbound.packetsReceived > state.lastReportedRxPackets {
                state.lastReportedRxPackets = inbound.packetsReceived
                newRx = inbound.packetsReceived
            }

            var codecToLog: NegotiatedAudioCodec?
            if !state.loggedNegotiatedCodec,
               let codec = snapshot.negotiatedCodec,
               codec.hasMeasuredMedia,
               (snapshot.transport?.isDTLSConnected == true || authorization.isBoundaryVerified) {
                state.loggedNegotiatedCodec = true
                codecToLog = codec
            }
            return (newRx, codecToLog)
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
        description: LKRTCSessionDescription,
        testingPhase: TestingNegotiationPhase? = nil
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

            pc.setRemoteDescription(description) { [weak self] error in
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
                    // Synchronize `.applyingAnswer` cancellation against a completion
                    // explicitly known to still be outstanding before settling the waiter.
                    if let testingPhase {
                        let stillOutstanding = self.stateLock.withLock { state -> Bool in
                            guard let w = state.remoteDescriptionWaiter else { return false }
                            return !w.completed && w.operationID == opID
                        }
                        if stillOutstanding {
                            self.testingHookOnPhaseEntered?(testingPhase)
                        }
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
                        // Cancellation already won before completion settled.
                        return
                    }
                    if hasError {
                        waiter.onComplete(.failure(.malformed))
                    } else {
                        waiter.onComplete(.success(()))
                    }
                }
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

    private func emit(_ event: LinkEvent) {
        guard !isClosingOrClosed else { return }
        let handler = stateLock.withLock { state -> (@Sendable (LinkEvent) -> Void)? in
            guard !state.closing, !state.closed else { return nil }
            return state.onEvent
        }
        guard let handler else { return }
        eventQueue.async { [weak self] in
            guard let self, !self.isClosingOrClosed else { return }
            handler(event)
        }
    }
}
