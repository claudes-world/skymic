// SPDX-License-Identifier: GPL-3.0-only

import CoreAudio
import Foundation
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import MicOutput

// MARK: - Read-Only Idle BlackHole Presence Probe (Never Touches Default Devices!)

/// Observes whether `BlackHole2ch_UID` is installed using strictly read-only Core Audio device-list
/// queries (`kAudioHardwarePropertyDevices` and `kAudioDevicePropertyDeviceUID`).
/// Never reads or writes default audio devices, never opens an audio unit, and never requests permissions.
final class IdleBlackHolePresenceWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "do.claude.skymic.mac.bhpresence", qos: .utility)
    private let lock = NSLock()
    private var installedBlock: AudioObjectPropertyListenerBlock?

    static func isBlackHolePresent() -> Bool {
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return false
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            0,
            nil,
            &size,
            &ids
        ) == noErr else {
            return false
        }
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for id in ids {
            var uidRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, &uidRef) == noErr,
               let uid = uidRef?.takeRetainedValue() as String?,
               uid == BlackHoleOutput.requiredDeviceUID
            {
                return true
            }
        }
        return false
    }

    func start(onPresenceChanged: @escaping @Sendable (Bool) -> Void) {
        stop()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            onPresenceChanged(Self.isBlackHolePresent())
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
        if status == noErr {
            lock.lock()
            installedBlock = block
            lock.unlock()
        }
        onPresenceChanged(Self.isBlackHolePresent())
    }

    func sampleNow(onPresenceChanged: @escaping @Sendable (Bool) -> Void) {
        queue.async {
            onPresenceChanged(Self.isBlackHolePresent())
        }
    }

    func stop() {
        lock.lock()
        let block = installedBlock
        installedBlock = nil
        lock.unlock()
        guard let block else {
            return
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
    }

    deinit {
        stop()
    }
}

// MARK: - Effect Runner Dependency Protocols (Injectable for Fake-Backed Unit Tests)

public protocol ReceiverSignalingDriving: AnyObject, Sendable {
    func reconcile(token: UInt64, port: UInt16?, activeLinkBoundaries: [UUID: LinkBoundary]) async
    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        commit: @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> Result<Void, SignalFailure>
    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply
    ) async -> Result<Void, SignalFailure>
    func cancelAllPairing() async
}

public protocol ReceiverRTCLinkHandle: AnyObject, Sendable {
    var id: UUID { get }
    var onEvent: (@Sendable (LinkEvent) -> Void)? { get set }
    var lastStatistics: RTCStatisticsSnapshot? { get }
    var lastNegotiatedCodec: NegotiatedAudioCodec? { get }
    var receivedAudioPackets: UInt64 { get }
    func acceptOfferAndPrepareAnswer(_ offerData: Data) async -> Result<Data, SignalFailure>
    @discardableResult
    func sendControl(_ control: Control) -> Bool
    func recheckBoundary()
    func close(reason: SignalFailure)
}

public protocol ReceiverRTCLinkCreating: Sendable {
    func makeReceiverLink(id: UUID, boundary: LinkBoundary) throws -> any ReceiverRTCLinkHandle
}

public protocol ReceiverPlayoutRouting: AnyObject, Sendable {
    func route(to link: (any ReceiverRTCLinkHandle)?)
    var activeRouteCount: Int { get }
    var maxObservedRouteCount: Int { get }
}

public extension ReceiverPlayoutRouting {
    var maxObservedRouteCount: Int { activeRouteCount }
}

public protocol ReceiverOutputDriving: AnyObject, Sendable {
    var onState: (@Sendable (UInt64, OutputState) -> Void)? { get set }
    var onDeviceReturned: (@Sendable () -> Void)? { get set }
    var levelDBFS: Float { get }
    var runningOutputUnitCount: Int { get }
    var maxRunningOutputUnitCount: Int { get }
    func setRunning(_ running: Bool, token: UInt64)
}

public extension ReceiverOutputDriving {
    var runningOutputUnitCount: Int { 0 }
    var maxRunningOutputUnitCount: Int { 0 }
}

// MARK: - Production Package Adapters (Wired in Compose.swift)

final class ProductionReceiverSignalingDriver: ReceiverSignalingDriving, @unchecked Sendable {
    let listener: SignalingListener
    let executor: CoreCredentialExecutor

    init(listener: SignalingListener, executor: CoreCredentialExecutor) {
        self.listener = listener
        self.executor = executor
    }

    func reconcile(token: UInt64, port: UInt16?, activeLinkBoundaries: [UUID: LinkBoundary]) async {
        _ = await listener.reconcile(token: token, port: port, activeLinkBoundaries: activeLinkBoundaries)
    }

    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        commit: @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> Result<Void, SignalFailure> {
        await listener.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: sdp, commit: commit)
    }

    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply
    ) async -> Result<Void, SignalFailure> {
        await listener.reject(linkID: linkID, ticket: ticket, session: session, reply: reply)
    }

    func cancelAllPairing() async {
        await executor.cancelAllPairing()
    }
}

final class ProductionReceiverRTCLink: ReceiverRTCLinkHandle, @unchecked Sendable {
    let link: RTCLink
    private let lock = NSLock()
    private var downstreamOnEvent: (@Sendable (LinkEvent) -> Void)?
    private var closed: Bool = false
    private var sawPositivePackets: Bool = false
    private var startupStatsTask: Task<Void, Never>?

    init(link: RTCLink) {
        self.link = link
        link.onEvent = { [weak self] event in
            self?.handleLinkEvent(event)
        }
    }

    deinit {
        stopStartupStatsPolling()
    }

    var id: UUID { link.id }

    var onEvent: (@Sendable (LinkEvent) -> Void)? {
        get { lock.withLock { downstreamOnEvent } }
        set {
            lock.withLock { downstreamOnEvent = newValue }
            if newValue == nil {
                stopStartupStatsPolling()
            }
        }
    }

    var lastStatistics: RTCStatisticsSnapshot? { link.lastStatistics }
    var lastNegotiatedCodec: NegotiatedAudioCodec? { link.lastNegotiatedCodec }
    var receivedAudioPackets: UInt64 { link.receivedAudioPackets }

    func acceptOfferAndPrepareAnswer(_ offerData: Data) async -> Result<Data, SignalFailure> {
        let res = await link.acceptOfferAndPrepareAnswer(offerData)
        return res.map(\.sdpData)
    }

    @discardableResult
    func sendControl(_ control: Control) -> Bool {
        link.sendControl(control)
    }

    func recheckBoundary() {
        link.recheckBoundary()
    }

    func close(reason: SignalFailure) {
        stopStartupStatsPolling()
        link.close(reason: reason)
    }

    private func handleLinkEvent(_ event: LinkEvent) {
        var shouldStartStartupPoll = false
        var shouldStopStartupPoll = false
        let handler: (@Sendable (LinkEvent) -> Void)? = lock.withLock {
            switch event {
            case .packets(let count) where count > 0:
                sawPositivePackets = true
                shouldStopStartupPoll = true
            case .closed:
                closed = true
                shouldStopStartupPoll = true
            case .transport(let ice, let dtls, let selected) where ice && dtls && selected != nil:
                if !closed && !sawPositivePackets && startupStatsTask == nil && link.receivedAudioPackets == 0 {
                    shouldStartStartupPoll = true
                }
            default:
                break
            }
            return downstreamOnEvent
        }
        if shouldStopStartupPoll {
            stopStartupStatsPolling()
        } else if shouldStartStartupPoll {
            startStartupStatsPollingIfNeeded()
        }
        handler?(event)
    }

    /// Once boundary verification succeeds and before the
    /// first verified `.packets(rx > 0)` arrives, request fresh statistics via `link.fetchStatistics()`
    /// just past WebRTC's 60 ms stats cache lifetime so startup does not wait for the 250 ms periodic
    /// poll. All existing `RTCLink` epoch, cache-lifetime, boundary, and certificate checks remain
    /// intact; polling stops immediately as soon as advancing verified packet counts arrive.
    private func startStartupStatsPollingIfNeeded() {
        let linkRef = self.link
        let task = Task { [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(65))
                guard !Task.isCancelled, let self else { return }
                let stillWaiting = self.lock.withLock { !(self.closed || self.sawPositivePackets) }
                guard stillWaiting, linkRef.receivedAudioPackets == 0 else { return }
                _ = await linkRef.fetchStatistics()
                if linkRef.receivedAudioPackets > 0 {
                    return
                }
            }
        }
        let installed = lock.withLock { () -> Bool in
            guard !closed, !sawPositivePackets, startupStatsTask == nil else { return false }
            startupStatsTask = task
            return true
        }
        if !installed {
            task.cancel()
        }
    }

    private func stopStartupStatsPolling() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let t = startupStatsTask
            startupStatsTask = nil
            return t
        }
        task?.cancel()
    }
}

struct ProductionReceiverRTCLinkFactory: ReceiverRTCLinkCreating {
    let router: PlayoutRouter
    let onCodecLogged: (@Sendable (NegotiatedAudioCodec) -> Void)?

    func makeReceiverLink(id: UUID, boundary: LinkBoundary) throws -> any ReceiverRTCLinkHandle {
        let config = RTCLinkConfiguration(
            opus: .production,
            requireExplicitGate: false,
            allowTestControlMessages: RTCLinkConfiguration.defaultAllowTestControlMessages,
            gatherTimeoutSeconds: 1.8,
            statsPollIntervalMs: 250,
            interfaceChecker: SystemBoundaryInterfaceChecker(),
            onNegotiatedCodecLogged: onCodecLogged
        )
        let link = try RTCLink.makeReceiver(
            id: id,
            boundary: boundary,
            playoutRouter: router,
            configuration: config
        )
        return ProductionReceiverRTCLink(link: link)
    }
}

final class ProductionPlayoutRouterAdapter: ReceiverPlayoutRouting, @unchecked Sendable {
    let router: PlayoutRouter

    init(router: PlayoutRouter) {
        self.router = router
    }

    func route(to link: (any ReceiverRTCLinkHandle)?) {
        let prod = link as? ProductionReceiverRTCLink
        router.route(to: prod?.link.playoutAdapter)
    }

    var activeRouteCount: Int {
        #if DEBUG
        PlayoutRouter.resourceCounters().installedRouterPulls
        #else
        (router.routedAdapter != nil && router.isOutputRunning) ? 1 : 0
        #endif
    }

    var maxObservedRouteCount: Int {
        #if DEBUG
        PlayoutRouter.resourceCounters().maxInstalledRouterPulls
        #else
        activeRouteCount
        #endif
    }
}

final class ProductionBlackHoleOutputDriver: ReceiverOutputDriving, @unchecked Sendable {
    let output: BlackHoleOutput

    init(output: BlackHoleOutput) {
        self.output = output
    }

    var onState: (@Sendable (UInt64, OutputState) -> Void)? {
        get { output.onState }
        set { output.onState = newValue }
    }

    var onDeviceReturned: (@Sendable () -> Void)? {
        get { output.onDeviceReturned }
        set { output.onDeviceReturned = newValue }
    }

    var levelDBFS: Float { output.levelDBFS }

    var runningOutputUnitCount: Int {
        #if DEBUG
        BlackHoleOutput.resourceCounters().runningOutputUnits
        #else
        output.metricsSnapshot().boundDeviceUID != nil ? 1 : 0
        #endif
    }

    var maxRunningOutputUnitCount: Int {
        #if DEBUG
        BlackHoleOutput.resourceCounters().maxRunningOutputUnits
        #else
        runningOutputUnitCount
        #endif
    }

    func setRunning(_ running: Bool, token: UInt64) {
        output.setRunning(running, token: token)
    }
}
