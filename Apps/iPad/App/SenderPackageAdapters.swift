// SPDX-License-Identifier: MIT

import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling

// MARK: - Effect Runner Dependency Protocols (Injectable for Fake-Backed Unit Tests)

public protocol SenderCaptureDriving: AnyObject, Sendable {
    var onState: (@MainActor @Sendable (CaptureState) -> Void)? { get set }
    var onInterruptionOnset: (@Sendable (UInt64) -> Void)? { get set }
    var onCaptureRecovered: (@Sendable (UInt64) -> Void)? { get set }
    var muted: Bool { get set }
    var levelDBFS: Float { get }
    var isSimulatorToneEnabled: Bool { get }
    var runningCaptureUnitCount: Int { get }
    var maxRunningCaptureUnitCount: Int { get }
    func setAppActive(_ active: Bool)
    func start(_ settings: CaptureSettings) throws
    func apply(_ settings: CaptureSettings)
    func retryNow()
    func stop()
}

public extension SenderCaptureDriving {
    var onInterruptionOnset: (@Sendable (UInt64) -> Void)? {
        get { nil }
        set {}
    }
    var onCaptureRecovered: (@Sendable (UInt64) -> Void)? {
        get { nil }
        set {}
    }
    var runningCaptureUnitCount: Int { 0 }
    var maxRunningCaptureUnitCount: Int { 0 }
}

public protocol SenderSignalingChannelHandle: AnyObject, Sendable {
    var boundary: LinkBoundary { get }
    func negotiate(session: UUID, offerSDP: Data, timeoutMs: UInt64) async -> Result<Data, SignalFailure>
    func close() async
}

public protocol SenderSignalingClientDriving: Sendable {
    func openSession(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore,
        timeoutMs: UInt64,
        handle: SignalingOpenHandle
    ) async -> Result<any SenderSignalingChannelHandle, SignalFailure>

    func pair(
        endpoint: PairingEndpoint,
        code: PairingCode,
        localID: DeviceID,
        localName: String,
        store: any PairingStore,
        handle: SignalingOpenHandle
    ) async -> PairingClientResult
}

public protocol SenderRTCLinkHandle: AnyObject, Sendable {
    var id: UUID { get }
    var onEvent: (@Sendable (LinkEvent) -> Void)? { get set }
    var lastStatistics: RTCStatisticsSnapshot? { get }
    var lastNegotiatedCodec: NegotiatedAudioCodec? { get }
    var deliveredPCMCallbacks: Int64 { get }
    var deliveredPCMFrames: Int64 { get }
    var outboundRTPPacketsSent: UInt64 { get }
    #if DEBUG
    func makeDebugLiveOutboundReader() -> (@Sendable () -> DebugLiveLinkOutboundMetrics?)
    #endif
    func prepareOffer() async -> Result<Data, SignalFailure>
    func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure>
    func setGate(_ open: Bool)
    @discardableResult
    func sendControl(_ control: Control) -> Bool
    func recheckBoundary()
    func close(reason: SignalFailure)
}

public extension SenderRTCLinkHandle {
    var deliveredPCMCallbacks: Int64 { 0 }
    var deliveredPCMFrames: Int64 { 0 }
    var outboundRTPPacketsSent: UInt64 { lastStatistics?.outboundAudio?.packetsSent ?? 0 }

    #if DEBUG
    func makeDebugLiveOutboundReader() -> (@Sendable () -> DebugLiveLinkOutboundMetrics?) {
        return { [weak self] in
            guard let self else { return nil }
            return DebugLiveLinkOutboundMetrics(
                pcmDeliveredCallbacks: self.deliveredPCMCallbacks,
                pcmDeliveredFrames: self.deliveredPCMFrames,
                rtpPacketsSent: self.outboundRTPPacketsSent
            )
        }
    }
    #endif
}

public protocol SenderRTCLinkCreating: Sendable {
    func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle
}

// MARK: - Production Package Adapters (Wired in Compose.swift)

final class ProductionSenderCaptureDriver: SenderCaptureDriving, @unchecked Sendable {
    let capture: MicrophoneCapture

    init(capture: MicrophoneCapture) {
        self.capture = capture
    }

    var onState: (@MainActor @Sendable (CaptureState) -> Void)? {
        get { capture.onState }
        set { capture.onState = newValue }
    }

    var onInterruptionOnset: (@Sendable (UInt64) -> Void)? {
        get { capture.onInterruptionOnset }
        set { capture.onInterruptionOnset = newValue }
    }

    var onCaptureRecovered: (@Sendable (UInt64) -> Void)? {
        get { capture.onCaptureRecovered }
        set { capture.onCaptureRecovered = newValue }
    }

    var muted: Bool {
        get { capture.muted }
        set { capture.muted = newValue }
    }

    var levelDBFS: Float { capture.levelDBFS }
    var isSimulatorToneEnabled: Bool { MicrophoneCapture.isSimulatorToneEnabled }
    #if DEBUG
    var runningCaptureUnitCount: Int { MicrophoneCapture.resourceCounters().runningCaptureUnits }
    var maxRunningCaptureUnitCount: Int { MicrophoneCapture.resourceCounters().maxRunningCaptureUnits }
    #else
    var runningCaptureUnitCount: Int { capture.state == .running ? 1 : 0 }
    var maxRunningCaptureUnitCount: Int { runningCaptureUnitCount }
    #endif

    func setAppActive(_ active: Bool) {
        capture.setAppActive(active)
    }

    func start(_ settings: CaptureSettings) throws {
        try capture.start(settings)
    }

    func apply(_ settings: CaptureSettings) {
        capture.apply(settings)
    }

    func retryNow() {
        capture.retryNow()
    }

    func stop() {
        capture.stop()
    }
}

final class ProductionSenderSignalingChannel: SenderSignalingChannelHandle, @unchecked Sendable {
    let channel: SignalingSessionChannel

    init(_ channel: SignalingSessionChannel) {
        self.channel = channel
    }

    var boundary: LinkBoundary { channel.boundary }

    func negotiate(session: UUID, offerSDP: Data, timeoutMs: UInt64) async -> Result<Data, SignalFailure> {
        await channel.negotiate(session: session, offerSDP: offerSDP, timeoutMs: timeoutMs)
    }

    func close() async {
        await channel.close()
    }
}

struct ProductionSenderSignalingDriver: SenderSignalingClientDriving {
    let client: SignalingClient
    let clock: any SignalingClock

    func openSession(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore,
        timeoutMs: UInt64,
        handle: SignalingOpenHandle
    ) async -> Result<any SenderSignalingChannelHandle, SignalFailure> {
        guard let endpointStr = peer.endpoint,
              let endpoint = try? PairingEndpoint.parse(endpointStr, allowDefaultPort: true)
        else {
            return .failure(.malformed)
        }
        let codec = CoreClientSessionCodec(
            localID: localID,
            pinnedPeer: peer,
            store: store,
            clock: clock
        )
        let result = await client.openSession(
            host: endpoint.host,
            port: endpoint.port,
            codec: codec,
            timeoutMs: timeoutMs,
            handle: handle
        )
        switch result {
        case .success(let channel):
            return .success(ProductionSenderSignalingChannel(channel))
        case .failure(let failure):
            return .failure(failure)
        }
    }

    func pair(
        endpoint: PairingEndpoint,
        code: PairingCode,
        localID: DeviceID,
        localName: String,
        store: any PairingStore,
        handle: SignalingOpenHandle
    ) async -> PairingClientResult {
        let codec = CoreClientPairingCodec(
            localID: localID,
            localName: localName,
            endpoint: endpoint,
            code: code,
            store: store,
            clock: clock
        )
        return await client.pair(
            host: endpoint.host,
            port: endpoint.port,
            codec: codec,
            timeoutMs: Timing.frameWaitTimeoutMs * 3,
            handle: handle
        )
    }
}

final class ProductionSenderRTCLink: SenderRTCLinkHandle, @unchecked Sendable {
    let link: RTCLink

    init(link: RTCLink) {
        self.link = link
    }

    var id: UUID { link.id }

    var onEvent: (@Sendable (LinkEvent) -> Void)? {
        get { link.onEvent }
        set { link.onEvent = newValue }
    }

    var lastStatistics: RTCStatisticsSnapshot? { link.lastStatistics }
    var lastNegotiatedCodec: NegotiatedAudioCodec? { link.lastNegotiatedCodec }
    var deliveredPCMCallbacks: Int64 { link.captureAdapter?.deliveredCallbacks ?? 0 }
    var deliveredPCMFrames: Int64 { link.captureAdapter?.deliveredFrames ?? 0 }
    var outboundRTPPacketsSent: UInt64 { link.lastStatistics?.outboundAudio?.packetsSent ?? 0 }

    #if DEBUG
    func makeDebugLiveOutboundReader() -> (@Sendable () -> DebugLiveLinkOutboundMetrics?) {
        let rtcLink = self.link
        let adapter = self.link.captureAdapter
        return { [weak rtcLink, weak adapter] in
            if rtcLink == nil && adapter == nil {
                return nil
            }
            return DebugLiveLinkOutboundMetrics(
                pcmDeliveredCallbacks: adapter?.deliveredCallbacks ?? 0,
                pcmDeliveredFrames: adapter?.deliveredFrames ?? 0,
                rtpPacketsSent: rtcLink?.lastStatistics?.outboundAudio?.packetsSent ?? 0
            )
        }
    }
    #endif

    func prepareOffer() async -> Result<Data, SignalFailure> {
        let res = await link.prepareOffer()
        return res.map(\.sdpData)
    }

    func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure> {
        await link.applyAnswer(answerData)
    }

    func setGate(_ open: Bool) {
        link.setGate(open)
    }

    @discardableResult
    func sendControl(_ control: Control) -> Bool {
        link.sendControl(control)
    }

    func recheckBoundary() {
        link.recheckBoundary()
    }

    func close(reason: SignalFailure) {
        link.close(reason: reason)
    }
}

struct ProductionSenderRTCLinkFactory: SenderRTCLinkCreating {
    let fanOut: CaptureFanOut
    let onCodecLogged: (@Sendable (NegotiatedAudioCodec) -> Void)?

    func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
        let config = RTCLinkConfiguration(
            opus: .production,
            requireExplicitGate: true,
            allowTestControlMessages: RTCLinkConfiguration.defaultAllowTestControlMessages,
            gatherTimeoutSeconds: 2.2,
            statsPollIntervalMs: 250,
            interfaceChecker: SystemBoundaryInterfaceChecker(),
            onNegotiatedCodecLogged: onCodecLogged
        )
        let link = try RTCLink.makeSender(
            id: id,
            boundary: boundary,
            fanOut: fanOut,
            configuration: config
        )
        return ProductionSenderRTCLink(link: link)
    }
}
