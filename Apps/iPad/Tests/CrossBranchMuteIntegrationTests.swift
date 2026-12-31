// SPDX-License-Identifier: MIT
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os
import XCTest
@testable import MicLink

// MARK: - Self-Contained Cross-Branch Harness (iPad App + Floating Window + Live Activity + Real ReceiverMachine)

private final class CrossBranchClock: MonotonicClock, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<UInt64>(initialState: 50_000_000_000)

    func nowNs() -> UInt64 { lock.withLock { $0 } }
    func nowMs() -> UInt64 { lock.withLock { $0 / 1_000_000 } }

    func advanceMs(_ deltaMs: UInt64) {
        lock.withLock { $0 &+= deltaMs * 1_000_000 }
    }
}

private final class CrossBranchAlarmScheduler: AlarmScheduling, @unchecked Sendable {
    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {}
    func cancel(epoch: UInt64, alarm: Alarm) {}
    func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm] { [] }
    func cancelAll() {}
}

private final class CrossBranchCaptureFake: SenderCaptureDriving, @unchecked Sendable {
    private struct State {
        var muted: Bool = false
        var levelDBFS: Float = -18.0
        var isStarted: Bool = false
        var mutedAtStart: [Bool] = []
        var onState: (@MainActor @Sendable (CaptureState) -> Void)?
        var onInterruptionOnset: (@Sendable (UInt64) -> Void)?
        var onCaptureRecovered: (@Sendable (UInt64) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    var isSimulatorToneEnabled: Bool = true

    var onState: (@MainActor @Sendable (CaptureState) -> Void)? {
        get { lock.withLock { $0.onState } }
        set { lock.withLock { $0.onState = newValue } }
    }

    var onInterruptionOnset: (@Sendable (UInt64) -> Void)? {
        get { lock.withLock { $0.onInterruptionOnset } }
        set { lock.withLock { $0.onInterruptionOnset = newValue } }
    }

    var onCaptureRecovered: (@Sendable (UInt64) -> Void)? {
        get { lock.withLock { $0.onCaptureRecovered } }
        set { lock.withLock { $0.onCaptureRecovered = newValue } }
    }

    var muted: Bool {
        get { lock.withLock { $0.muted } }
        set { lock.withLock { $0.muted = newValue } }
    }

    var levelDBFS: Float {
        get { lock.withLock { $0.levelDBFS } }
        set { lock.withLock { $0.levelDBFS = newValue } }
    }

    var isStarted: Bool { lock.withLock { $0.isStarted } }
    var mutedAtStart: [Bool] { lock.withLock { $0.mutedAtStart } }

    func setAppActive(_ active: Bool) {}

    func start(_ settings: CaptureSettings) throws {
        let cb = lock.withLock { st -> (@MainActor @Sendable (CaptureState) -> Void)? in
            st.isStarted = true
            st.mutedAtStart.append(st.muted)
            return st.onState
        }
        if let cb {
            Task { @MainActor in cb(.running) }
        }
    }

    func apply(_ settings: CaptureSettings) {}
    func retryNow() {}

    func stop() {
        lock.withLock { $0.isStarted = false }
    }

    func emitState(_ state: CaptureState) {
        let cb = lock.withLock { $0.onState }
        if let cb {
            Task { @MainActor in cb(state) }
        }
    }
}

private final class CrossBranchSignalingChannelFake: SenderSignalingChannelHandle, @unchecked Sendable {
    let boundary: LinkBoundary
    private static let answerData = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)

    init(boundary: LinkBoundary) { self.boundary = boundary }

    func negotiate(session: UUID, offerSDP: Data, timeoutMs: UInt64) async -> Result<Data, SignalFailure> {
        .success(Self.answerData)
    }

    func close() async {}
}

private final class CrossBranchSignalingFake: SenderSignalingClientDriving, @unchecked Sendable {
    let boundary: LinkBoundary

    init(boundary: LinkBoundary) { self.boundary = boundary }

    func openSession(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore,
        timeoutMs: UInt64,
        handle: SignalingOpenHandle
    ) async -> Result<any SenderSignalingChannelHandle, SignalFailure> {
        .success(CrossBranchSignalingChannelFake(boundary: boundary))
    }

    func pair(
        endpoint: PairingEndpoint,
        code: PairingCode,
        localID: DeviceID,
        localName: String,
        store: any PairingStore,
        handle: SignalingOpenHandle
    ) async -> PairingClientResult {
        .failed(.cancelled)
    }
}

private final class CrossBranchRTCLinkFake: SenderRTCLinkHandle, @unchecked Sendable {
    let id: UUID
    let boundary: LinkBoundary

    private struct State {
        var onEvent: (@Sendable (LinkEvent) -> Void)?
        var sentWireFrames: [Data] = []
        var sentControls: [Control] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let codec = ControlCodec()
    private static let offerData = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)

    var lastStatistics: RTCStatisticsSnapshot?
    var lastNegotiatedCodec: NegotiatedAudioCodec?

    var onEvent: (@Sendable (LinkEvent) -> Void)? {
        get { lock.withLock { $0.onEvent } }
        set { lock.withLock { $0.onEvent = newValue } }
    }

    init(id: UUID, boundary: LinkBoundary) {
        self.id = id
        self.boundary = boundary
    }

    func prepareOffer() async -> Result<Data, SignalFailure> { .success(Self.offerData) }
    func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure> { .success(()) }
    func setGate(_ open: Bool) {}

    @discardableResult
    func sendControl(_ control: Control) -> Bool {
        guard let wire = try? codec.encode(control, direction: .initiatorToResponder) else {
            return false
        }
        lock.withLock {
            $0.sentWireFrames.append(wire)
            $0.sentControls.append(control)
        }
        return true
    }

    func recheckBoundary() {}
    func close(reason: SignalFailure) {}

    func sentWireFramesSnapshot() -> [Data] {
        lock.withLock { $0.sentWireFrames }
    }

    func sentControlsSnapshot() -> [Control] {
        lock.withLock { $0.sentControls }
    }

    func deliverInboundWireFrame(_ wire: Data) throws {
        let decoded = try codec.decode(wire, direction: .responderToInitiator)
        let cb = lock.withLock { $0.onEvent }
        cb?(.control(decoded))
    }

    func emitTransportVerifiedAndChannelOpen() {
        let cb = lock.withLock { $0.onEvent }
        cb?(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        cb?(.channelOpen)
    }
}

private final class CrossBranchRTCLinkFactoryFake: SenderRTCLinkCreating, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[CrossBranchRTCLinkFake]>(initialState: [])

    var latestLink: CrossBranchRTCLinkFake? {
        lock.withLock { $0.last }
    }

    func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
        let link = CrossBranchRTCLinkFake(id: id, boundary: boundary)
        lock.withLock { $0.append(link) }
        return link
    }
}

@MainActor
private final class CrossBranchLiveActivityDriver: LiveActivityDriving {
    var areActivitiesEnabled: Bool = true
    var activeHandles: [LiveActivityHandle] = []
    private(set) var displayedStateByID: [String: MicLinkActivityAttributes.ContentState] = [:]
    private var nextID: Int = 1

    func displayedState(for id: String) -> MicLinkActivityAttributes.ContentState? {
        displayedStateByID[id]
    }

    func existingActivities() -> [LiveActivityHandle] { activeHandles }

    func requestActivity(
        attributes: MicLinkActivityAttributes,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> LiveActivityHandle {
        let id = "cb-act-\(nextID)"
        nextID += 1
        let handle = LiveActivityHandle(id: id, sessionID: attributes.sessionID, systemState: .active)
        activeHandles.append(handle)
        displayedStateByID[id] = state
        return handle
    }

    func updateActivity(id: String, state: MicLinkActivityAttributes.ContentState, staleDate: Date?) async {
        if activeHandles.contains(where: { $0.id == id }) {
            displayedStateByID[id] = state
        }
    }

    func endActivity(
        id: String,
        finalState: MicLinkActivityAttributes.ContentState?,
        dismissalPolicy: LiveActivityDismissalPolicy
    ) async {
        activeHandles.removeAll { $0.id == id }
        if let finalState {
            displayedStateByID[id] = finalState
        }
    }

    func observeActivityState(
        id: String,
        onStateChange: @escaping @MainActor (LiveActivitySystemState) -> Void
    ) -> (@MainActor () -> Void)? {
        nil
    }
}

@MainActor
private final class CrossBranchFloatingControlDriver: FloatingControlDriving {
    private var sm: FloatingControlStateMachine
    private let nowNs: () -> UInt64

    private(set) var lastInput: FloatingControlInput?
    private(set) var notifyExternalMuteCount: Int = 0
    private(set) var isAwaitingStopTeardown: Bool = false

    var isEnabled: Bool = false {
        didSet {
            guard isEnabled != oldValue else { return }
            execute(sm.setEnabled(isEnabled, isSupported: true, nowNs: nowNs()))
            if isEnabled {
                isAwaitingStopTeardown = false
            } else if sm.pipLifecycle == .active || sm.pipLifecycle == .starting || sm.pipLifecycle == .stopping {
                isAwaitingStopTeardown = true
            } else {
                isAwaitingStopTeardown = false
                let completion = onDisableTeardownCompleted
                onDisableTeardownCompleted = nil
                completion?()
            }
        }
    }

    var isPictureInPictureSupported: Bool { sm.isSupported }
    var isPictureInPicturePossible: Bool { isEnabled && sm.isSupported }
    var windowStatus: FloatingWindowStatus { sm.windowStatus }
    var isWindowOpen: Bool { sm.windowStatus.isOpen }
    var playEligibility: FloatingPlayEligibility { sm.playEligibility(nowNs: nowNs()) }
    var requiresTwoTapUnmute: Bool { sm.requiresTwoTapUnmute }
    var isAudioInterrupted: Bool { sm.isAudioInterrupted }
    var displayState: FloatingDisplayState { sm.displayState }

    var onRequestMuted: ((Bool) -> Void)?
    var onMuteAction: ((FloatingMuteAction) -> Void)?
    var onWindowStatusChanged: ((FloatingWindowStatus) -> Void)?
    var onRequiresTwoTapUnmuteChanged: ((Bool) -> Void)?
    var onCallback: ((FloatingCallbackRecord) -> Void)?
    var onDisableTeardownCompleted: (() -> Void)?

    private var lastPublishedStatus: FloatingWindowStatus = .disabled
    private var lastPublishedRequiresTwoTap: Bool = false

    init(nowNs: @escaping () -> UInt64) {
        self.sm = FloatingControlStateMachine(isSupported: true)
        self.nowNs = nowNs
    }

    func update(_ input: FloatingControlInput) {
        lastInput = input
        execute(sm.applyConfirmedInput(input, nowNs: nowNs()))
    }

    func setAppInBackground(_ inBackground: Bool) {
        execute(sm.setAppInBackground(inBackground, nowNs: nowNs()))
    }

    func restorePersistedTwoTapRequirement(_ required: Bool) {
        execute(sm.restorePersistedTwoTapRequirement(required))
    }

    func notifyAudioInterruptionBegan() {
        execute(sm.handleAudioInterruptionBegan(nowNs: nowNs()))
    }

    func notifyAudioInterruptionEnded() {
        execute(sm.handleAudioInterruptionEnded(nowNs: nowNs()))
    }

    func notifyMediaServicesReset() {
        execute(sm.handleMediaServicesReset(nowNs: nowNs()))
    }

    func notifyExternalMute() {
        notifyExternalMuteCount += 1
        execute(sm.handleExternalMute(nowNs: nowNs()))
    }

    func openFloatingWindow() {
        sm.noteUserInitiatedPiPStart(nowNs: nowNs())
        execute(sm.handlePiPWillStart(nowNs: nowNs()))
        execute(sm.handlePiPDidStart(nowNs: nowNs()))
    }

    func closeFloatingWindow() {
        execute(sm.handlePiPWillStop(nowNs: nowNs()))
        execute(sm.handlePiPDidStop())
    }

    func forceCompletePendingTeardown() {
        isAwaitingStopTeardown = false
        onDisableTeardownCompleted = nil
        if sm.pipLifecycle != .inactive {
            _ = sm.handlePiPDidStop()
        }
    }

    private func execute(_ effects: FloatingStateEffects) {
        if let frame = effects.renderFrame {
            _ = sm.handleFrameEnqueued(frame, nowNs: nowNs())
        }
        if let action = effects.muteAction {
            if let onMuteAction {
                onMuteAction(action)
            } else {
                onRequestMuted?(action.requestedMuted)
            }
        } else if let requestedMuted = effects.requestMuted {
            onRequestMuted?(requestedMuted)
        }
        let currentTwoTap = sm.requiresTwoTapUnmute
        if currentTwoTap != lastPublishedRequiresTwoTap {
            lastPublishedRequiresTwoTap = currentTwoTap
            onRequiresTwoTapUnmuteChanged?(currentTwoTap)
        }
        let currentStatus = sm.windowStatus
        if currentStatus != lastPublishedStatus {
            lastPublishedStatus = currentStatus
            onWindowStatusChanged?(currentStatus)
        }
    }
}

/// Bridges a real `iPadAppComposer` (iPad app + floating window + Live Activity + single `SenderEffectRunner` owner)
/// with a real `MicLinkCore.ReceiverMachine` over protocol v2 `ControlCodec` JSON frames.
@MainActor
private final class CrossBranchWireBridge {
    static let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
    static let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
    static let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11)
    private static let sampleSDP = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)

    let codec = ControlCodec()
    let clock: CrossBranchClock
    let peer: PeerRecord
    let pairingStore: InMemoryPairingStore
    let suiteName: String
    let defaults: UserDefaults

    var muteStore: MuteStateStore!
    var capture: CrossBranchCaptureFake!
    var rtcFactory: CrossBranchRTCLinkFactoryFake!
    var liveActivityDriver: CrossBranchLiveActivityDriver!
    var floatingDriver: CrossBranchFloatingControlDriver?
    var composer: iPadAppComposer!

    var receiver = ReceiverMachine()
    var receiverLinkID = UUID()
    private var deliveredSenderFrameCount: Int = 0

    init() throws {
        self.clock = CrossBranchClock()
        self.peer = PeerRecord(
            id: Self.macID,
            revision: UUID(uuidString: "22222222-3333-4444-5555-666666666666")!,
            name: "Mac Studio",
            key: Data(repeating: 0xCC, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        self.pairingStore = InMemoryPairingStore()
        try self.pairingStore.replaceLocal(peer)
        self.suiteName = "do.claude.skymic.crossbranch.\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: suiteName)!
        bootFreshReceiver()
        spawnIPadProcess()
    }

    func tearDown() {
        composer?.shutdown()
        defaults.removePersistentDomain(forName: suiteName)
    }

    func bootFreshReceiver() {
        receiver = ReceiverMachine()
        let t = clock.nowMs()
        _ = receiver.step(.credential(active: peer.revision), nowMs: t, newID: UUID.init)
        _ = receiver.step(.boot(Timing.defaultPort), nowMs: t, newID: UUID.init)
        _ = receiver.step(
            .listener(
                token: receiver.state.listenerToken,
                .listening(address: Self.boundary.localAddress, index: Self.boundary.localInterfaceIndex, port: Timing.defaultPort),
                invalidLinks: []
            ),
            nowMs: t,
            newID: UUID.init
        )
    }

    func spawnIPadProcess() {
        composer?.shutdown()
        floatingDriver = nil
        deliveredSenderFrameCount = 0
        muteStore = MuteStateStore(userDefaults: defaults)
        capture = CrossBranchCaptureFake()
        rtcFactory = CrossBranchRTCLinkFactoryFake()
        liveActivityDriver = CrossBranchLiveActivityDriver()
        let clockRef = clock
        composer = iPadAppComposer(
            localID: Self.localID,
            localName: "iPad Pro",
            pairingStore: pairingStore,
            capture: capture,
            signaling: CrossBranchSignalingFake(boundary: Self.boundary),
            rtcFactory: rtcFactory,
            clock: clockRef,
            alarmScheduler: CrossBranchAlarmScheduler(),
            muteStateStore: muteStore,
            userDefaults: defaults,
            floatingControlDriverFactory: { [weak self] in
                let drv = CrossBranchFloatingControlDriver(nowNs: { clockRef.nowNs() })
                self?.floatingDriver = drv
                return drv
            },
            isApplicationActive: { true },
            installSystemMonitors: false,
            startRefreshTimer: false,
            liveActivityDriver: liveActivityDriver,
            initialPeerForTesting: peer
        )
    }

    func waitUntil(timeoutSeconds: Double = 15.0, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }

    func deliverReceiverEffectsToIPad(_ effects: [Effect], on link: CrossBranchRTCLinkFake) throws {
        for eff in effects {
            if case let .link(_, id, .send(ctrl)) = eff, id == receiverLinkID {
                let wire = try codec.encode(ctrl, direction: .responderToInitiator)
                try link.deliverInboundWireFrame(wire)
            }
        }
    }

    func pumpSenderWireFramesToReceiver(from link: CrossBranchRTCLinkFake) throws -> [Control] {
        let frames = link.sentWireFramesSnapshot()
        guard frames.count > deliveredSenderFrameCount else { return [] }
        var delivered: [Control] = []
        let epoch = receiver.state.epoch
        for idx in deliveredSenderFrameCount..<frames.count {
            let decoded = try codec.decode(frames[idx], direction: .initiatorToResponder)
            delivered.append(decoded)
            clock.advanceMs(5)
            let eff = receiver.step(
                .link(epoch: epoch, id: receiverLinkID, .control(decoded)),
                nowMs: clock.nowMs(),
                newID: UUID.init
            )
            try deliverReceiverEffectsToIPad(eff, on: link)
        }
        deliveredSenderFrameCount = frames.count
        return delivered
    }

    func connectAndBringLive() async throws -> CrossBranchRTCLinkFake {
        composer.start()
        let committed = await waitUntil {
            self.composer.runner.currentSnapshot().machine.state.staged?.committed == true
        }
        XCTAssertTrue(committed, "Expected sender staged link to commit")
        let link = try XCTUnwrap(rtcFactory.latestLink)
        let session = try XCTUnwrap(composer.runner.currentSnapshot().machine.state.staged?.session)

        // Stage and verify link on real ReceiverMachine.
        receiverLinkID = UUID()
        let ticket = UUID()
        let rxEpoch = receiver.state.epoch
        _ = receiver.step(
            .offer(
                id: receiverLinkID,
                ticket: ticket,
                peer: Self.localID,
                revision: peer.revision,
                session: session,
                boundary: Self.boundary,
                sdp: Self.sampleSDP
            ),
            nowMs: clock.nowMs(),
            newID: UUID.init
        )
        _ = receiver.step(.link(epoch: rxEpoch, id: receiverLinkID, .created(.success(()))), nowMs: clock.nowMs(), newID: UUID.init)
        _ = receiver.step(.link(epoch: rxEpoch, id: receiverLinkID, .answerReady(ticket: ticket, revision: peer.revision, .success(Self.sampleSDP))), nowMs: clock.nowMs(), newID: UUID.init)
        if receiver.state.output != .running {
            _ = receiver.step(.output(token: receiver.state.outputToken, .running), nowMs: clock.nowMs(), newID: UUID.init)
        }
        _ = receiver.step(.replied(id: receiverLinkID, ticket: ticket, .success(())), nowMs: clock.nowMs(), newID: UUID.init)
        _ = receiver.step(.link(epoch: rxEpoch, id: receiverLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: Self.boundary)), nowMs: clock.nowMs(), newID: UUID.init)
        let openEff = receiver.step(.link(epoch: rxEpoch, id: receiverLinkID, .channelOpen), nowMs: clock.nowMs(), newID: UUID.init)

        // Bring iPad link verified + open -> emits initial state(seq: 1, muted:, muteRev: 0).
        link.emitTransportVerifiedAndChannelOpen()
        let sentInitialState = await waitUntil { !link.sentWireFramesSnapshot().isEmpty }
        XCTAssertTrue(sentInitialState, "Expected sender to send initial protocol v2 state snapshot")

        try deliverReceiverEffectsToIPad(openEff, on: link)
        _ = try pumpSenderWireFramesToReceiver(from: link)

        // Deliver RTP packets on ReceiverMachine -> selects active link and emits selected health.
        clock.advanceMs(10)
        let selEff = receiver.step(.link(epoch: rxEpoch, id: receiverLinkID, .packets(10)), nowMs: clock.nowMs(), newID: UUID.init)
        XCTAssertEqual(receiver.state.active?.id, receiverLinkID)
        XCTAssertEqual(receiver.state.active?.phase, .receiving)
        try deliverReceiverEffectsToIPad(selEff, on: link)

        let promoted = await waitUntil {
            self.composer.model.connectionPhase == .connected
                && self.composer.runner.currentSnapshot().machine.state.active?.id == link.id
                && self.composer.liveActivityManager.currentActivityID != nil
        }
        XCTAssertTrue(promoted, "Expected sender link promoted, connected, and Live Activity running")
        await composer.liveActivityManager.flushPendingOperations()
        return link
    }
}

// MARK: - Cross-Branch Integration Tests

@MainActor
final class CrossBranchMuteIntegrationTests: XCTestCase {

    /// Combination 1: Mute from the Mac while the floating window is open AND the Live Activity is running
    /// must mute through the single `SenderEffectRunner` owner and update the iPad app, floating window,
    /// and Live Activity together (plus confirm back to the Mac over protocol v2).
    func testMacMuteWhileFloatingWindowOpenAndLiveActivityRunningUpdatesAllThreeSurfaces() async throws {
        let bridge = try CrossBranchWireBridge()
        defer { bridge.tearDown() }

        let link = try await bridge.connectAndBringLive()

        // Enable and open floating window while live sending.
        bridge.composer.floatingControlEnabled = true
        let drv = try XCTUnwrap(bridge.floatingDriver)
        drv.openFloatingWindow()
        XCTAssertTrue(drv.isWindowOpen)
        XCTAssertEqual(drv.displayState, .micOn)

        // Verify Live Activity is running and live.
        let activityID = try XCTUnwrap(bridge.composer.liveActivityManager.currentActivityID)
        let preState = try XCTUnwrap(bridge.liveActivityDriver.displayedState(for: activityID))
        XCTAssertEqual(preState.micState, .live)
        XCTAssertFalse(preState.isMuted)
        XCTAssertFalse(bridge.composer.model.muted)
        XCTAssertFalse(bridge.capture.muted)

        let disarmCountBefore = drv.notifyExternalMuteCount

        // Mac requests remote Mute -> protocol v2 JSON -> iPad SenderEffectRunner!
        bridge.clock.advanceMs(20)
        let macMuteEff = bridge.receiver.step(.requestMute(true), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        XCTAssertNotNil(bridge.receiver.pendingMuteRequest)
        try bridge.deliverReceiverEffectsToIPad(macMuteEff, on: link)

        // Wait for iPad app, floating window, and Live Activity to ALL reflect Muted.
        let allMuted = await bridge.waitUntil {
            bridge.capture.muted
                && bridge.composer.model.muted
                && bridge.composer.runner.currentSnapshot().muteOrder == 1
                && drv.displayState == .muted
                && bridge.liveActivityDriver.displayedState(for: activityID)?.micState == .muted
        }
        await bridge.composer.liveActivityManager.flushPendingOperations()
        XCTAssertTrue(allMuted, "Mac mute must propagate to capture, iPad app, floating window, and Live Activity")

        // 1. Single owner & durable persistence
        XCTAssertTrue(bridge.capture.muted)
        XCTAssertTrue(bridge.muteStore.load().muted)
        XCTAssertEqual(bridge.composer.runner.currentSnapshot().muteOrder, 1)

        // 2. iPad app model
        XCTAssertTrue(bridge.composer.model.muted)
        XCTAssertEqual(bridge.composer.model.primaryStatusTitle, "Muted")
        XCTAssertEqual(bridge.composer.model.muteOrder, 1)

        // 3. Floating window
        XCTAssertTrue(drv.isWindowOpen)
        XCTAssertEqual(drv.displayState, .muted)
        XCTAssertEqual(drv.lastInput?.muted, true)
        XCTAssertGreaterThan(drv.notifyExternalMuteCount, disarmCountBefore, "External Mac mute must disarm floating window")

        // 4. Live Activity
        let postState = try XCTUnwrap(bridge.liveActivityDriver.displayedState(for: activityID))
        XCTAssertEqual(postState.micState, .muted)
        XCTAssertTrue(postState.isMuted)
        XCTAssertEqual(postState.muteOrder, 1)
        XCTAssertEqual(postState.statusTitle, "Muted")
        XCTAssertTrue(postState.isWaveformFlat)

        // 5. Wire confirmation reaches Mac ReceiverMachine and confirms mute!
        let delivered = try bridge.pumpSenderWireFramesToReceiver(from: link)
        XCTAssertTrue(
            delivered.contains { if case .state(_, _, _, muted: true, muteRev: 1) = $0 { return true }; return false },
            "Expected protocol v2 state(muted: true, muteRev: 1) sent to Mac"
        )
        XCTAssertNil(bridge.receiver.pendingMuteRequest)
        XCTAssertEqual(bridge.receiver.state.active?.muted, true)
        XCTAssertEqual(bridge.receiver.state.active?.muteRevision, 1)
    }

    /// Combination 2: Mute from the Live Activity while the Mac receiver (and island) is active must
    /// flow through `SenderEffectRunner` and reach `ReceiverMachine` with the updated `muteRev`.
    func testLiveActivityMuteWhileMacActiveReachesReceiverWithUpdatedMuteRevision() async throws {
        let bridge = try CrossBranchWireBridge()
        defer { bridge.tearDown() }

        let link = try await bridge.connectAndBringLive()
        bridge.composer.floatingControlEnabled = true
        let drv = try XCTUnwrap(bridge.floatingDriver)
        drv.openFloatingWindow()

        let activityID = try XCTUnwrap(bridge.composer.liveActivityManager.currentActivityID)
        let sessionID = try XCTUnwrap(bridge.composer.liveActivityManager.currentSessionID)
        XCTAssertEqual(bridge.receiver.state.active?.muted, false)
        XCTAssertEqual(bridge.receiver.state.active?.muteRevision, 0)

        // Tap Mute on the Live Activity.
        let accepted = bridge.composer.liveActivityManager.handleSetMutedIntent(
            sessionID: sessionID,
            desiredMuted: true,
            expectedMuteOrder: nil
        )
        XCTAssertTrue(accepted, "Current-session Live Activity Mute must be accepted")

        let mutedLocally = await bridge.waitUntil {
            bridge.capture.muted
                && bridge.composer.model.muted
                && bridge.composer.runner.currentSnapshot().muteOrder == 1
                && drv.displayState == .muted
                && bridge.liveActivityDriver.displayedState(for: activityID)?.micState == .muted
        }
        await bridge.composer.liveActivityManager.flushPendingOperations()
        XCTAssertTrue(mutedLocally, "Live Activity mute must update capture, iPad app, floating window, and Live Activity")
        XCTAssertTrue(bridge.muteStore.load().muted)

        // Pump wire v2 state frame into real Mac ReceiverMachine.
        let sentToMac = try bridge.pumpSenderWireFramesToReceiver(from: link)
        XCTAssertTrue(
            sentToMac.contains { if case .state(_, _, _, muted: true, muteRev: 1) = $0 { return true }; return false },
            "Live Activity mute must send wire state(muted: true, muteRev: 1) to Mac"
        )
        XCTAssertEqual(bridge.receiver.state.active?.phase, .receiving)
        XCTAssertEqual(bridge.receiver.state.active?.muted, true)
        XCTAssertEqual(bridge.receiver.state.active?.muteRevision, 1)
        XCTAssertFalse(bridge.receiver.isMuteStateUnknown(at: bridge.clock.nowMs()))
    }

    /// Combination 3: Mac unmute carrying an outdated `muteOrder` (`muteRev`) after a Mute in the
    /// Live Activity MUST be refused by `SenderEffectRunner`, keeping capture muted and replying
    /// with the current authoritative state so the Mac settles to Muted at the newer revision.
    func testMacUnmuteWithOutdatedMuteOrderAfterLiveActivityMuteIsRefused() async throws {
        let bridge = try CrossBranchWireBridge()
        defer { bridge.tearDown() }

        let link = try await bridge.connectAndBringLive()
        let activityID = try XCTUnwrap(bridge.composer.liveActivityManager.currentActivityID)
        let sessionID = try XCTUnwrap(bridge.composer.liveActivityManager.currentSessionID)

        // 1. Mute once from the Mac so Mac learns muted=true at muteRev=1.
        bridge.clock.advanceMs(20)
        let macMuteEff = bridge.receiver.step(.requestMute(true), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(macMuteEff, on: link)
        let mutedAt1 = await bridge.waitUntil {
            bridge.capture.muted
                && bridge.composer.runner.currentSnapshot().muteOrder == 1
                && bridge.liveActivityDriver.displayedState(for: activityID)?.muteOrder == 1
        }
        XCTAssertTrue(mutedAt1)
        _ = try bridge.pumpSenderWireFramesToReceiver(from: link)
        XCTAssertEqual(bridge.receiver.state.active?.muted, true)
        XCTAssertEqual(bridge.receiver.state.active?.muteRevision, 1)

        // 2. Mac clicks Unmute based on muteRev=1 -> produces wire muteRequest(muted: false, muteRev: 1),
        //    held in flight while the user taps Mute in the Live Activity!
        bridge.clock.advanceMs(20)
        let staleMacUnmuteEff = bridge.receiver.step(.requestMute(false), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        XCTAssertEqual(bridge.receiver.pendingMuteRequest?.desiredMuted, false)
        XCTAssertEqual(bridge.receiver.pendingMuteRequest?.baseMuteRevision, 1)

        // 3. Before the Mac's unmute reaches the iPad, user taps Mute in the Live Activity -> raises muteOrder to 2!
        let laAccepted = bridge.composer.liveActivityManager.handleSetMutedIntent(
            sessionID: sessionID,
            desiredMuted: true,
            expectedMuteOrder: nil
        )
        XCTAssertTrue(laAccepted)
        let advancedTo2 = await bridge.waitUntil {
            bridge.composer.runner.currentSnapshot().muteOrder == 2
                && bridge.liveActivityDriver.displayedState(for: activityID)?.muteOrder == 2
        }
        XCTAssertTrue(advancedTo2)
        // Hold the wire state(rev=2) until after the stale Mac unmute arrives on iPad, simulating wire crossing!
        let framesBeforeStaleUnmute = link.sentWireFramesSnapshot()
        let frameCountBeforeStaleUnmute = framesBeforeStaleUnmute.count
        var maxSeqBeforeStaleUnmute: UInt64 = 0
        for raw in framesBeforeStaleUnmute {
            if case let .state(seq, _, _, _, _) = try bridge.codec.decode(raw, direction: .initiatorToResponder) {
                maxSeqBeforeStaleUnmute = max(maxSeqBeforeStaleUnmute, seq)
            }
        }

        // 4. Now deliver the Mac's outdated Unmute (muteRev=1 != current muteOrder=2) to the iPad!
        try bridge.deliverReceiverEffectsToIPad(staleMacUnmuteEff, on: link)

        let refusalReplySent = await bridge.waitUntil {
            let allFrames = link.sentWireFramesSnapshot()
            guard allFrames.count > frameCountBeforeStaleUnmute else { return false }
            let postStaleFrames = allFrames[frameCountBeforeStaleUnmute...]
            return postStaleFrames.contains { raw in
                guard let decoded = try? bridge.codec.decode(raw, direction: .initiatorToResponder) else {
                    return false
                }
                if case let .state(seq, _, _, muted: true, muteRev: 2) = decoded,
                   seq > maxSeqBeforeStaleUnmute
                {
                    return true
                }
                return false
            }
        }
        XCTAssertTrue(
            refusalReplySent,
            "Refused outdated Mac unmute must append a new state(muted: true, muteRev: 2) with a higher sequence number"
        )

        // Decode ONLY frames appended after the stale unmute and require a new state(muted: true, muteRev: 2) with seq > prior max.
        let postStaleFrames = Array(link.sentWireFramesSnapshot().dropFirst(frameCountBeforeStaleUnmute))
        let postStaleControls = try postStaleFrames.map {
            try bridge.codec.decode($0, direction: .initiatorToResponder)
        }
        XCTAssertTrue(
            postStaleControls.contains { ctrl in
                if case let .state(seq, _, _, muted: true, muteRev: 2) = ctrl,
                   seq > maxSeqBeforeStaleUnmute
                {
                    return true
                }
                return false
            },
            "Expected new refusal state(muted: true, muteRev: 2) with seq > \(maxSeqBeforeStaleUnmute) in \(postStaleControls)"
        )

        // Microphone MUST stay muted, muteOrder MUST NOT advance past 2, and Live Activity stays muted at order 2!
        XCTAssertTrue(bridge.capture.muted, "Outdated Mac unmute after Live Activity mute MUST NEVER unmute microphone")
        XCTAssertTrue(bridge.composer.model.muted)
        XCTAssertEqual(bridge.composer.runner.currentSnapshot().muteOrder, 2)
        XCTAssertEqual(bridge.liveActivityDriver.displayedState(for: activityID)?.micState, .muted)
        XCTAssertEqual(bridge.liveActivityDriver.displayedState(for: activityID)?.muteOrder, 2)

        // 5. Pump the refusal state(muted: true, muteRev: 2) back to Mac -> Mac settles cleanly to Muted at rev 2!
        _ = try bridge.pumpSenderWireFramesToReceiver(from: link)
        XCTAssertNil(bridge.receiver.pendingMuteRequest, "Mac pending unmute must settle cleanly to iPad's winning Muted state")
        XCTAssertEqual(bridge.receiver.state.active?.muted, true)
        XCTAssertEqual(bridge.receiver.state.active?.muteRevision, 2)

        // 6. Fresh Mac Unmute with current muteRev=2 + fresh audio health succeeds cleanly (liveness).
        bridge.clock.advanceMs(20)
        let freshHealthEff = bridge.receiver.step(.link(epoch: bridge.receiver.state.epoch, id: bridge.receiverLinkID, .packets(20)), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(freshHealthEff, on: link)
        let freshUnmuteEff = bridge.receiver.step(.requestMute(false), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(freshUnmuteEff, on: link)

        let unmutedCleanly = await bridge.waitUntil {
            !bridge.capture.muted
                && !bridge.composer.model.muted
                && bridge.composer.runner.currentSnapshot().muteOrder == 3
        }
        XCTAssertTrue(unmutedCleanly, "Fresh Mac unmute carrying matching muteRev=2 must succeed")
    }

    /// Combination 4: Restarting the iPad app after a remote Mute from the Mac MUST preserve muted
    /// state across relaunch and across the next Start (capture starts muted from sample 0, Live
    /// Activity and floating window start muted, and Mac reconnects muted with zero unmuted window).
    func testIPadAppRestartAfterMacMuteStaysMutedAcrossRelaunchAndNewStart() async throws {
        let bridge = try CrossBranchWireBridge()
        defer { bridge.tearDown() }

        // Process 1: live unmuted session -> Mac sends remote Mute.
        let link1 = try await bridge.connectAndBringLive()
        XCTAssertFalse(bridge.capture.muted)

        bridge.clock.advanceMs(20)
        let macMuteEff = bridge.receiver.step(.requestMute(true), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(macMuteEff, on: link1)

        let mutedInProc1 = await bridge.waitUntil {
            bridge.capture.muted
                && bridge.composer.model.muted
                && MuteStateStore(userDefaults: bridge.defaults).load().muted
        }
        XCTAssertTrue(mutedInProc1, "Mac mute must mute capture and persist through production MuteStateStore before shutdown")
        XCTAssertTrue(
            MuteStateStore(userDefaults: bridge.defaults).load().muted,
            "Production UserDefaults-backed MuteStateStore must persist muted=true before shutdown"
        )
        _ = try bridge.pumpSenderWireFramesToReceiver(from: link1)

        // Simulate full iPad app restart (new iPadAppComposer + brand-new production MuteStateStore on the same isolated UserDefaults suite).
        let proc1MuteStore = bridge.muteStore
        bridge.bootFreshReceiver()
        bridge.spawnIPadProcess()
        XCTAssertTrue(bridge.muteStore !== proc1MuteStore, "Each simulated process must use a fresh production MuteStateStore instance")
        XCTAssertTrue(bridge.muteStore.load().muted, "Fresh production MuteStateStore must read persisted muted=true before Start")

        // Immediately after relaunch (before tapping Start): stays muted, never auto-starts!
        XCTAssertTrue(bridge.composer.model.muted, "Restarted iPad app must display Muted immediately after relaunch")
        XCTAssertTrue(bridge.composer.runner.currentSnapshot().machine.state.muted)
        XCTAssertFalse(bridge.composer.model.wanted, "Restarted iPad app must not auto-start sending")
        XCTAssertFalse(bridge.capture.isStarted, "Capture must not start before user taps Start")

        // Enable floating window and tap Start -> capture MUST start muted from sample 0!
        bridge.composer.floatingControlEnabled = true
        let drv2 = try XCTUnwrap(bridge.floatingDriver)
        drv2.openFloatingWindow()

        let link2 = try await bridge.connectAndBringLive()
        let activityID2 = try XCTUnwrap(bridge.composer.liveActivityManager.currentActivityID)
        await bridge.composer.liveActivityManager.flushPendingOperations()

        XCTAssertEqual(bridge.capture.mutedAtStart, [true], "Capture MUST start with muted == true on restart after Mac mute")
        XCTAssertTrue(bridge.capture.muted)
        XCTAssertTrue(bridge.composer.model.muted)
        XCTAssertEqual(drv2.displayState, .muted)
        XCTAssertEqual(bridge.liveActivityDriver.displayedState(for: activityID2)?.micState, .muted)
        XCTAssertEqual(bridge.liveActivityDriver.displayedState(for: activityID2)?.isMuted, true)

        // First wire state sent on link2 must tell Mac muted=true so Mac reconnects directly in Muted state.
        let firstState = link2.sentControlsSnapshot().first {
            if case .state = $0 { return true }
            return false
        }
        if case let .state(_, _, _, sentMuted, _) = firstState {
            XCTAssertTrue(sentMuted, "First wire state after restart must report muted=true")
        } else {
            XCTFail("Expected initial .state control on link2")
        }
        XCTAssertEqual(bridge.receiver.state.active?.muted, true, "Mac must reconnect directly in Muted state")
    }

    // MARK: - Slice r04c Fix 1 & 2: Exact Button == Runner Table & Cross-Branch Paused/Output Missing

    /// Proves Fix 2 across every state in the table:
    /// `LinkedSenderView.makeMuteButtonBinding(model:...).isEnabled` equals whether the REAL
    /// `SenderEffectRunner` accepts that button's request, with visible disabled reason whenever
    /// disabled, while Live Activity and Floating Control agree in every running/paused/interrupted state.
    func testAppUnmuteButtonEnabledMatchesRunnerAcceptanceAcrossStateTable() async throws {
        enum ScenarioKind {
            case stoppedMuted
            case stoppedUnmuted
            case runningMutedLive
            case runningMutedOutputMissing
            case runningUnmutedLive
            case runningPausedMuted(CaptureState)
            case runningPausedUnmuted(CaptureState)
            case runningExternalInterruptedMuted
            case runningExternalInterruptedUnmuted
        }

        let scenarios: [(String, ScenarioKind, Bool)] = [
            ("stopped-muted", .stoppedMuted, true),
            ("stopped-unmuted", .stoppedUnmuted, true),
            ("running-muted-live", .runningMutedLive, true),
            ("running-muted-mac-output-missing", .runningMutedOutputMissing, true),
            ("running-unmuted-live", .runningUnmutedLive, true),
            ("paused-starting-muted", .runningPausedMuted(.starting), false),
            ("paused-recovering-muted", .runningPausedMuted(.recovering), false),
            ("paused-interrupted-generic-muted", .runningPausedMuted(.interrupted("")), false),
            ("paused-interrupted-call-muted", .runningPausedMuted(.interrupted("a phone call")), false),
            ("paused-noInput-muted", .runningPausedMuted(.noInputAvailable), false),
            ("paused-covered-muted", .runningPausedMuted(.microphoneCoveredOrMuted("")), false),
            ("paused-needsForeground-muted", .runningPausedMuted(.needsForeground), false),
            ("external-interruption-latch-muted", .runningExternalInterruptedMuted, false),
            ("paused-interrupted-unmuted", .runningPausedUnmuted(.interrupted("")), true),
            ("paused-recovering-unmuted", .runningPausedUnmuted(.recovering), true),
            ("external-interruption-latch-unmuted", .runningExternalInterruptedUnmuted, true),
        ]

        for (name, kind, expectedEnabled) in scenarios {
            let bridge = try CrossBranchWireBridge()
            defer { bridge.tearDown() }

            switch kind {
            case .stoppedMuted:
                bridge.composer.runner.setMute(true, origin: .appButton)
                let ready = await bridge.waitUntil { !bridge.composer.model.wanted && bridge.composer.model.muted }
                XCTAssertTrue(ready, name)

            case .stoppedUnmuted:
                let ready = await bridge.waitUntil { !bridge.composer.model.wanted && !bridge.composer.model.muted }
                XCTAssertTrue(ready, name)

            case .runningMutedLive:
                _ = try await bridge.connectAndBringLive()
                bridge.composer.runner.setMute(true, origin: .appButton)
                let ready = await bridge.waitUntil {
                    bridge.composer.model.wanted && bridge.composer.model.muted && bridge.composer.model.capture == .running
                }
                XCTAssertTrue(ready, name)

            case .runningMutedOutputMissing:
                let link = try await bridge.connectAndBringLive()
                bridge.composer.runner.setMute(true, origin: .appButton)
                let mutedReady = await bridge.waitUntil { bridge.composer.model.muted }
                XCTAssertTrue(mutedReady, name)
                // Mac loses output -> sends health(output: false) to iPad.
                bridge.clock.advanceMs(20)
                let outEff = bridge.receiver.step(.output(token: bridge.receiver.state.outputToken, .deviceMissing), nowMs: bridge.clock.nowMs(), newID: UUID.init)
                try bridge.deliverReceiverEffectsToIPad(outEff, on: link)
                let outMissing = await bridge.waitUntil { bridge.composer.model.activeLink?.macOutputAvailable == false }
                XCTAssertTrue(outMissing, name)

            case .runningUnmutedLive:
                _ = try await bridge.connectAndBringLive()

            case .runningPausedMuted(let pauseState):
                bridge.composer.floatingControlEnabled = true
                _ = try await bridge.connectAndBringLive()
                bridge.floatingDriver?.openFloatingWindow()
                bridge.composer.runner.setMute(true, origin: .appButton)
                let mutedReady = await bridge.waitUntil { bridge.composer.model.muted }
                XCTAssertTrue(mutedReady, name)
                bridge.capture.emitState(pauseState)
                let expectedWire = CaptureStateWireName.name(for: pauseState)
                let pausedReady = await bridge.waitUntil {
                    CaptureStateWireName.name(for: bridge.composer.model.capture) == expectedWire
                }
                XCTAssertTrue(pausedReady, name)
                await bridge.composer.liveActivityManager.flushPendingOperations()

            case .runningPausedUnmuted(let pauseState):
                _ = try await bridge.connectAndBringLive()
                bridge.capture.emitState(pauseState)
                let expectedWire = CaptureStateWireName.name(for: pauseState)
                let pausedReady = await bridge.waitUntil {
                    CaptureStateWireName.name(for: bridge.composer.model.capture) == expectedWire
                }
                XCTAssertTrue(pausedReady, name)

            case .runningExternalInterruptedMuted:
                bridge.composer.floatingControlEnabled = true
                _ = try await bridge.connectAndBringLive()
                bridge.floatingDriver?.openFloatingWindow()
                bridge.composer.runner.setMute(true, origin: .appButton)
                let mutedReady = await bridge.waitUntil { bridge.composer.model.muted }
                XCTAssertTrue(mutedReady, name)
                bridge.composer.handleAudioInterruptionBegan()
                let intReady = await bridge.waitUntil { bridge.composer.model.isAudioInterrupted }
                XCTAssertTrue(intReady, name)
                await bridge.composer.liveActivityManager.flushPendingOperations()

            case .runningExternalInterruptedUnmuted:
                _ = try await bridge.connectAndBringLive()
                bridge.composer.handleAudioInterruptionBegan()
                let intReady = await bridge.waitUntil { bridge.composer.model.isAudioInterrupted }
                XCTAssertTrue(intReady, name)
            }

            let model = bridge.composer.effectiveModel
            let tracker = MuteButtonPressTracker()
            let binding = LinkedSenderView.makeMuteButtonBinding(
                model: model,
                tracker: tracker,
                onSetMute: { _ in }
            )
            XCTAssertEqual(binding.isEnabled, expectedEnabled, "Row \(name): unexpected binding.isEnabled")
            if !binding.isEnabled {
                XCTAssertFalse((binding.disabledReason ?? "").isEmpty, "Row \(name): disabled Unmute must show reason")
                XCTAssertEqual(binding.title, "Unmute", "Row \(name): Mute must never be disabled")
            } else {
                XCTAssertNil(binding.disabledReason, "Row \(name): enabled button must have nil disabledReason")
            }

            // Verify agreement with Live Activity and Floating Control when active.
            if let actID = bridge.composer.liveActivityManager.currentActivityID,
               let sessID = bridge.composer.liveActivityManager.currentSessionID,
               let laState = bridge.liveActivityDriver.displayedState(for: actID)
            {
                if model.muted {
                    XCTAssertEqual(!laState.isUnmuteDisabled, binding.isEnabled, "Row \(name): Live Activity must agree with app Unmute")
                    if !binding.isEnabled {
                        XCTAssertFalse(
                            bridge.composer.liveActivityManager.handleSetMutedIntent(
                                sessionID: sessID,
                                desiredMuted: false,
                                expectedMuteOrder: model.muteOrder
                            ),
                            "Row \(name): Live Activity must reject Unmute when app disables it"
                        )
                    }
                } else {
                    XCTAssertFalse(laState.isUnmuteDisabled, "Row \(name): Live Activity Mute must stay enabled")
                }
            }
            if let drv = bridge.floatingDriver, drv.isWindowOpen, !binding.isEnabled {
                let elig = drv.playEligibility
                XCTAssertTrue(
                    elig == .refusedCapturePaused || elig == .refusedInterrupted || elig == .refusedCaptureOff,
                    "Row \(name): Floating window must also refuse Play when app disables Unmute (got \(elig))"
                )
            }

            // Drive the REAL SenderEffectRunner directly using the exact request from the button and compare!
            let req = binding.renderedRequest
            let runnerAccepted: Bool
            if req.targetMuted {
                let exp = expectation(description: "mute-\(name)")
                var accepted = false
                bridge.composer.runner.setMute(true, origin: .appButton) { ok in
                    accepted = ok
                    exp.fulfill()
                }
                await fulfillment(of: [exp], timeout: 15.0)
                runnerAccepted = accepted
            } else if !req.wasRunning {
                let exp = expectation(description: "unmute-stopped-\(name)")
                var accepted = false
                bridge.composer.runner.setUnmuteWhileStopped(
                    expectedEpoch: req.captureEpoch,
                    expectedMuteOrder: req.muteOrder
                ) { ok in
                    accepted = ok
                    exp.fulfill()
                }
                await fulfillment(of: [exp], timeout: 15.0)
                runnerAccepted = accepted
            } else {
                runnerAccepted = bridge.composer.runner.setMuteIfCurrentSessionSync(
                    expectedEpoch: req.captureEpoch,
                    muted: false,
                    expectedMuteOrder: req.muteOrder,
                    requireActiveAudioPath: false,
                    origin: .appButton
                )
            }

            XCTAssertEqual(
                binding.isEnabled,
                runnerAccepted,
                "Row \(name): app button enabled (\(binding.isEnabled)) MUST equal real runner accepts (\(runnerAccepted))"
            )
        }

        // Also test captureStarted == false (waiting for permission while wanted == true) for both muted and unmuted!
        for startMuted in [true, false] {
            let clock = CrossBranchClock()
            let capture = CrossBranchCaptureFake()
            capture.isSimulatorToneEnabled = false
            let rtcFactory = CrossBranchRTCLinkFactoryFake()
            let peer = PeerRecord(
                id: CrossBranchWireBridge.macID,
                revision: UUID(),
                name: "Mac Studio",
                key: Data(repeating: 0xCC, count: 32),
                endpoint: "100.64.10.1:47611"
            )!
            let store = InMemoryPairingStore()
            try store.replaceLocal(peer)
            var initState = MachineState()
            initState.muted = startMuted
            let runner = SenderEffectRunner(
                localID: CrossBranchWireBridge.localID,
                store: store,
                capture: capture,
                signaling: CrossBranchSignalingFake(boundary: CrossBranchWireBridge.boundary),
                rtcFactory: rtcFactory,
                clock: clock,
                alarmScheduler: CrossBranchAlarmScheduler(),
                requestRecordPermission: {
                    try? await Task.sleep(for: .seconds(30))
                    return false
                },
                checkRecordPermissionStatus: { .undetermined },
                initialMachine: SenderMachine(state: initState)
            )
            defer { runner.shutdown() }
            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))

            let snap = runner.currentSnapshot()
            XCTAssertTrue(snap.machine.state.wanted)
            XCTAssertFalse(snap.machine.state.captureStarted)
            let model = iPadSenderModel.from(
                machineState: snap.machine.state,
                pairedMac: PairedMacSummary(revision: peer.revision, name: peer.name, endpoint: peer.endpoint ?? ""),
                inputLevelDBFS: nil,
                networkQuality: .empty,
                settings: CaptureSettings(),
                nowMs: snap.nowMs,
                muteOrder: snap.muteOrder,
                isAudioInterrupted: snap.isAudioInterrupted,
                confirmedCaptureMuted: snap.confirmedCaptureMuted
            )
            let tracker = MuteButtonPressTracker()
            let binding = LinkedSenderView.makeMuteButtonBinding(model: model, tracker: tracker, onSetMute: { _ in })
            let req = binding.renderedRequest
            let runnerAccepted: Bool
            if req.targetMuted {
                let exp = expectation(description: "perm-pending-mute-\(startMuted)")
                var ok = false
                runner.setMute(true, origin: .appButton) { accepted in
                    ok = accepted
                    exp.fulfill()
                }
                await fulfillment(of: [exp], timeout: 15.0)
                runnerAccepted = ok
            } else {
                runnerAccepted = runner.setMuteIfCurrentSessionSync(
                    expectedEpoch: req.captureEpoch,
                    muted: false,
                    expectedMuteOrder: req.muteOrder,
                    requireActiveAudioPath: false,
                    origin: .appButton
                )
            }
            XCTAssertEqual(binding.isEnabled, !startMuted)
            XCTAssertEqual(
                binding.isEnabled,
                runnerAccepted,
                "waitingForPermission (muted=\(startMuted)): button enabled MUST equal real runner accepts"
            )
        }
    }

    /// Cross-branch test proving Fixes 1 & 2 together when capture pauses (and resumes) and when
    /// Mac output goes missing (and returns): neither device offers an Unmute the iPad must refuse,
    /// and both re-enable automatically when the cause ends.
    func testCrossBranchPausedAndOutputMissingDisableUnmuteAndRecoverWhenCauseEnds() async throws {
        let bridge = try CrossBranchWireBridge()
        defer { bridge.tearDown() }

        let link = try await bridge.connectAndBringLive()
        let actID = try XCTUnwrap(bridge.composer.liveActivityManager.currentActivityID)

        // Mute from Mac -> both sides muted at rev 1.
        bridge.clock.advanceMs(20)
        let macMuteEff = bridge.receiver.step(.requestMute(true), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(macMuteEff, on: link)
        let mutedBoth = await bridge.waitUntil { bridge.composer.model.muted && bridge.capture.muted }
        XCTAssertTrue(mutedBoth)
        _ = try bridge.pumpSenderWireFramesToReceiver(from: link)

        // 1. Capture pauses while muted -> BOTH iPad app, Live Activity, and Mac island disable Unmute!
        bridge.capture.emitState(.interrupted(""))
        let pausedOnIPad = await bridge.waitUntil {
            bridge.composer.model.capture == .interrupted("")
                && !bridge.composer.model.canToggleMuteInApp
        }
        XCTAssertTrue(pausedOnIPad)
        XCTAssertEqual(bridge.composer.model.unmuteDisabledReason, "Microphone is paused")
        await bridge.composer.liveActivityManager.flushPendingOperations()
        XCTAssertEqual(bridge.liveActivityDriver.displayedState(for: actID)?.isUnmuteDisabled, true)

        _ = try bridge.pumpSenderWireFramesToReceiver(from: link)
        XCTAssertEqual(bridge.receiver.state.active?.phase, .paused)
        XCTAssertEqual(bridge.receiver.state.active?.muted, true)
        XCTAssertTrue(bridge.receiver.canRequestMute, "Mac Mute must stay allowed while capture is paused")
        XCTAssertFalse(bridge.receiver.canRequestUnmute, "Mac Unmute must be disabled while capture is paused")
        XCTAssertTrue(bridge.receiver.step(.requestMute(false), nowMs: bridge.clock.nowMs(), newID: UUID.init).isEmpty)

        // 2. Cause ends (capture resumes) -> iPad app, Live Activity, and Mac all re-enable Unmute cleanly!
        bridge.capture.emitState(.running)
        let resumedOnIPad = await bridge.waitUntil {
            bridge.composer.model.capture == .running && bridge.composer.model.canToggleMuteInApp
        }
        XCTAssertTrue(resumedOnIPad)
        XCTAssertNil(bridge.composer.model.unmuteDisabledReason)
        await bridge.composer.liveActivityManager.flushPendingOperations()
        XCTAssertEqual(bridge.liveActivityDriver.displayedState(for: actID)?.isUnmuteDisabled, false)

        _ = try bridge.pumpSenderWireFramesToReceiver(from: link)
        bridge.clock.advanceMs(20)
        let rxPacketEff = bridge.receiver.step(
            .link(epoch: bridge.receiver.state.epoch, id: bridge.receiverLinkID, .packets(30)),
            nowMs: bridge.clock.nowMs(),
            newID: UUID.init
        )
        try bridge.deliverReceiverEffectsToIPad(rxPacketEff, on: link)

        XCTAssertEqual(bridge.receiver.state.active?.phase, .receiving)
        XCTAssertTrue(bridge.receiver.canRequestUnmute, "Mac Unmute must re-enable once capture resumes")

        // 3. Mac output goes missing while muted -> Mac disables Unmute (no false timeout / Mute unknown).
        bridge.clock.advanceMs(20)
        let missingEff = bridge.receiver.step(.output(token: bridge.receiver.state.outputToken, .deviceMissing), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(missingEff, on: link)
        XCTAssertTrue(bridge.receiver.canRequestMute, "Mac Mute must stay allowed while output is missing")
        XCTAssertFalse(bridge.receiver.canRequestUnmute, "Mac Unmute must be disabled while output is missing")
        XCTAssertTrue(bridge.receiver.step(.requestMute(false), nowMs: bridge.clock.nowMs(), newID: UUID.init).isEmpty)

        // 4. Mac output returns -> Mac re-enables Unmute and remote Unmute succeeds end-to-end!
        bridge.clock.advanceMs(20)
        let returnEff = bridge.receiver.step(.output(token: bridge.receiver.state.outputToken, .running), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(returnEff, on: link)
        let pktsAfterReturn = bridge.receiver.step(.link(epoch: bridge.receiver.state.epoch, id: bridge.receiverLinkID, .packets(50)), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(pktsAfterReturn, on: link)
        let iPadSeesOutputReady = await bridge.waitUntil { bridge.composer.model.isAudioPathActiveToMac }
        XCTAssertTrue(iPadSeesOutputReady)
        XCTAssertTrue(bridge.receiver.canRequestUnmute, "Mac Unmute must re-enable when output returns")

        let unmuteEff = bridge.receiver.step(.requestMute(false), nowMs: bridge.clock.nowMs(), newID: UUID.init)
        try bridge.deliverReceiverEffectsToIPad(unmuteEff, on: link)
        let unmutedCleanly = await bridge.waitUntil { !bridge.capture.muted && !bridge.composer.model.muted }
        XCTAssertTrue(unmutedCleanly)
    }
}
