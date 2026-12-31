// SPDX-License-Identifier: GPL-3.0-only

import CoreAudio
import Foundation
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import MicOutput

// MARK: - Read-Only Idle Loopback Presence Probe (Never Touches Default Devices!)

/// Observes whether any usable known virtual loopback output device (`KnownOutputDevices.ordered`:
/// SkyMic first, then BlackHole 2ch) is available using the SAME capability-aware selector as
/// `BlackHoleOutput` (`KnownOutputDevices.preferredUsableDevice()`).
/// Runs a bounded 5-second recheck timer while started (including while SkyMic is selected, as well
/// as while using fallback or when nothing usable is found), so both fallback-to-SkyMic recovery and
/// SkyMic capability loss are observed without adding extra Core Audio listeners.
/// Never reads or writes default audio devices, never opens an audio unit, and never requests permissions.
final class IdleBlackHolePresenceWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "do.claude.skymic.mac.bhpresence", qos: .utility)
    private let lock = NSLock()
    private let probe: @Sendable () -> KnownOutputDevice?
    private let recheckIntervalNs: UInt64
    private let installSystemListener: Bool

    private var installedBlock: AudioObjectPropertyListenerBlock?
    private var recheckTimer: DispatchSourceTimer?
    private var onDeviceChanged: (@Sendable (KnownOutputDevice?) -> Void)?
    private var hasReportedInitial: Bool = false
    private var lastReportedDevice: KnownOutputDevice?

    init(
        probe: @escaping @Sendable () -> KnownOutputDevice? = { KnownOutputDevices.preferredUsableDevice() },
        recheckIntervalNs: UInt64 = BlackHoleOutput.preferredRecheckIntervalNs,
        installSystemListener: Bool = true
    ) {
        self.probe = probe
        self.recheckIntervalNs = max(5_000_000, recheckIntervalNs)
        self.installSystemListener = installSystemListener
    }

    static func preferredPresentDevice() -> KnownOutputDevice? {
        KnownOutputDevices.preferredUsableDevice()
    }

    static func isBlackHolePresent() -> Bool {
        preferredPresentDevice() != nil
    }

    var isRecheckTimerArmedForTesting: Bool {
        lock.withLock { recheckTimer != nil }
    }

    #if DEBUG
    func flushQueueForTesting() {
        queue.sync {}
    }
    #endif

    func start(onDeviceChanged: @escaping @Sendable (KnownOutputDevice?) -> Void) {
        stop()
        lock.withLock {
            self.onDeviceChanged = onDeviceChanged
            self.hasReportedInitial = false
            self.lastReportedDevice = nil
        }

        if installSystemListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.evaluateAndSyncTimerOnQueue(forceDeliver: false)
            }
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                queue,
                block
            )
            if status == noErr {
                lock.withLock { installedBlock = block }
            }
        }

        evaluateAndSyncTimerOnQueue(forceDeliver: true)
    }

    func sampleNow(onDeviceChanged: @escaping @Sendable (KnownOutputDevice?) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let device = self.probe()
            onDeviceChanged(device)
            self.syncRecheckTimer(for: device)
        }
    }

    func stop() {
        let (block, timer): (AudioObjectPropertyListenerBlock?, DispatchSourceTimer?) = lock.withLock {
            let b = installedBlock
            let t = recheckTimer
            installedBlock = nil
            recheckTimer = nil
            onDeviceChanged = nil
            hasReportedInitial = false
            lastReportedDevice = nil
            return (b, t)
        }
        if let timer {
            timer.setEventHandler {}
            timer.cancel()
        }
        if let block {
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
    }

    private func evaluateAndSyncTimerOnQueue(forceDeliver: Bool) {
        let device = probe()
        let callback: (@Sendable (KnownOutputDevice?) -> Void)? = lock.withLock {
            guard let cb = onDeviceChanged else { return nil }
            let changed = !hasReportedInitial || lastReportedDevice != device
            hasReportedInitial = true
            lastReportedDevice = device
            return (forceDeliver || changed) ? cb : nil
        }
        syncRecheckTimer(for: device)
        callback?(device)
    }

    private func syncRecheckTimer(for _: KnownOutputDevice?) {
        let timerToCancel: DispatchSourceTimer? = lock.withLock {
            guard onDeviceChanged != nil else {
                let existing = recheckTimer
                recheckTimer = nil
                return existing
            }
            if recheckTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                let intervalNs = recheckIntervalNs
                let leewayNs = min(UInt64(250_000_000), max(UInt64(1_000_000), intervalNs / 10))
                timer.schedule(
                    deadline: .now() + .nanoseconds(Int(intervalNs)),
                    repeating: .nanoseconds(Int(intervalNs)),
                    leeway: .nanoseconds(Int(leewayNs))
                )
                timer.setEventHandler { [weak self] in
                    self?.evaluateAndSyncTimerOnQueue(forceDeliver: false)
                }
                recheckTimer = timer
                timer.resume()
            }
            return nil
        }
        if let timerToCancel {
            timerToCancel.setEventHandler {}
            timerToCancel.cancel()
        }
    }

    deinit {
        stop()
    }
}

/// Single-shot Core Audio plug-in list reader for detecting macOS audio overload (>= 200 plug-ins).
final class CoreAudioOverloadChecker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "do.claude.skymic.mac.audiooverload", qos: .utility)
    private let readPlugInCount: @Sendable () -> Int?

    init(readPlugInCount: @escaping @Sendable () -> Int? = CoreAudioOverloadChecker.systemPlugInCount) {
        self.readPlugInCount = readPlugInCount
    }

    static func systemPlugInCount() -> Int? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyPlugInList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size
        )
        guard status == noErr else { return nil }
        return Int(size) / MemoryLayout<AudioObjectID>.size
    }

    func checkOnce(completion: @escaping @Sendable (Bool) -> Void) {
        let reader = self.readPlugInCount
        queue.async {
            completion(MacReceiverModel.isAudioOverloaded(plugInCount: reader()))
        }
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
    func route(to link: (any ReceiverRTCLinkHandle)?) -> RouteResult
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
    func syncIdleOutputAttachment(isIdle: Bool)
}

public extension ReceiverOutputDriving {
    var runningOutputUnitCount: Int { 0 }
    var maxRunningOutputUnitCount: Int { 0 }
    func syncIdleOutputAttachment(isIdle: Bool) {}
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
        link.close(reason: reason)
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

    func route(to link: (any ReceiverRTCLinkHandle)?) -> RouteResult {
        if let link {
            guard let prod = link as? ProductionReceiverRTCLink,
                  let adapter = prod.link.playoutAdapter else {
                return .failed
            }
            return router.route(to: adapter)
        }
        return router.route(to: nil)
    }

    var activeRouteCount: Int {
        #if DEBUG
        PlayoutRouter.resourceCounters().activeRoutes
        #else
        (router.routedAdapter != nil && router.isOutputRunning) ? 1 : 0
        #endif
    }

    var maxObservedRouteCount: Int {
        #if DEBUG
        PlayoutRouter.resourceCounters().maxActiveRoutes
        #else
        activeRouteCount
        #endif
    }
}

final class ProductionBlackHoleOutputDriver: ReceiverOutputDriving, @unchecked Sendable {
    let output: BlackHoleOutput
    private let router: PlayoutRouter
    private let analyzedOutput: any LoopbackOutput
    private let attachLock = NSLock()
    private var attached = false

    init(output: BlackHoleOutput, router: PlayoutRouter, analyzedOutput: any LoopbackOutput) {
        self.output = output
        self.router = router
        self.analyzedOutput = analyzedOutput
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
        if running {
            let shouldAttach: Bool = attachLock.withLock {
                guard !attached else { return false }
                attached = true
                return true
            }
            if shouldAttach {
                router.setOutput(analyzedOutput)
            }
        }
        output.setRunning(running, token: token)
    }

    func syncIdleOutputAttachment(isIdle: Bool) {
        guard isIdle else { return }
        let shouldDetach: Bool = attachLock.withLock {
            guard attached else { return false }
            attached = false
            return true
        }
        if shouldDetach {
            router.setOutput(nil)
        }
    }
}
