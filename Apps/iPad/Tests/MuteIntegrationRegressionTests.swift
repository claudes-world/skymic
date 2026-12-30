// SPDX-License-Identifier: MIT
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os
import UIKit
import XCTest
@testable import MicLink

// MARK: - Self-Contained Deterministic Harness for Post-Merge Verification of, 2, 3, and 8

private final class PostMergeClock: MonotonicClock, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<UInt64>(initialState: 20_000_000_000)

    func nowNs() -> UInt64 { lock.withLock { $0 } }
    func nowMs() -> UInt64 { lock.withLock { $0 / 1_000_000 } }

    func advanceMs(_ deltaMs: UInt64) {
        lock.withLock { $0 &+= deltaMs * 1_000_000 }
    }
}

private final class PostMergeAlarmScheduler: AlarmScheduling, @unchecked Sendable {
    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {}
    func cancel(epoch: UInt64, alarm: Alarm) {}
    func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm] { [] }
    func cancelAll() {}
}

private final class PostMergeMuteStore: MuteStatePersisting, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<PersistedMuteState>(
        initialState: PersistedMuteState(muted: false, requiresTwoTapUnmute: false)
    )

    func load() -> PersistedMuteState { lock.withLock { $0 } }

    func save(muted: Bool, requiresTwoTapUnmute: Bool) {
        lock.withLock {
            $0 = PersistedMuteState(muted: muted, requiresTwoTapUnmute: requiresTwoTapUnmute)
        }
    }
}

private final class PostMergeCaptureFake: SenderCaptureDriving, @unchecked Sendable {
    private struct State {
        var muted: Bool = false
        var levelDBFS: Float = -18.0
        var interruptionGen: UInt64 = 0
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

    func setAppActive(_ active: Bool) {}

    func start(_ settings: CaptureSettings) throws {
        let cb = lock.withLock { $0.onState }
        if let cb {
            Task { @MainActor in cb(.running) }
        }
    }

    func apply(_ settings: CaptureSettings) {}
    func retryNow() {}
    func stop() {}

    func emitState(_ state: CaptureState) {
        let cb = lock.withLock { $0.onState }
        if let cb {
            Task { @MainActor in cb(state) }
        }
    }

    @discardableResult
    func emitInterruptionOnset() -> UInt64 {
        let (cb, gen) = lock.withLock { state -> ((@Sendable (UInt64) -> Void)?, UInt64) in
            state.interruptionGen &+= 1
            return (state.onInterruptionOnset, state.interruptionGen)
        }
        cb?(gen)
        return gen
    }

    func emitCaptureRecovered(gen: UInt64? = nil) {
        let (cb, resolved) = lock.withLock { state in
            (state.onCaptureRecovered, gen ?? state.interruptionGen)
        }
        cb?(resolved)
    }
}

private final class PostMergeSignalingChannelFake: SenderSignalingChannelHandle, @unchecked Sendable {
    let boundary: LinkBoundary
    private static let answerData = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)

    init(boundary: LinkBoundary) { self.boundary = boundary }

    func negotiate(session: UUID, offerSDP: Data, timeoutMs: UInt64) async -> Result<Data, SignalFailure> {
        .success(Self.answerData)
    }

    func close() async {}
}

private final class PostMergeSignalingFake: SenderSignalingClientDriving, @unchecked Sendable {
    let boundary: LinkBoundary

    init(boundary: LinkBoundary) { self.boundary = boundary }

    func openSession(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore,
        timeoutMs: UInt64,
        handle: SignalingOpenHandle
    ) async -> Result<any SenderSignalingChannelHandle, SignalFailure> {
        .success(PostMergeSignalingChannelFake(boundary: boundary))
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

private final class PostMergeRTCLinkFake: SenderRTCLinkHandle, @unchecked Sendable {
    let id: UUID
    let boundary: LinkBoundary
    private struct State {
        var onEvent: (@Sendable (LinkEvent) -> Void)?
        var lastSentStateSeq: UInt64 = 0
        var nextHealthSeq: UInt64 = 1
        var nextRx: UInt64 = 25
    }
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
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
        if case let .state(seq, _, _, _, _) = control {
            lock.withLock { $0.lastSentStateSeq = max($0.lastSentStateSeq, seq) }
        }
        return true
    }

    func recheckBoundary() {}
    func close(reason: SignalFailure) {}

    var currentSentStateSeq: UInt64 {
        lock.withLock { $0.lastSentStateSeq }
    }

    func bringToActiveAudioPath() {
        let cb = lock.withLock { $0.onEvent }
        cb?(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        cb?(.channelOpen)
    }

    func emitFreshHealth() {
        let (cb, seq, ack, rx) = lock.withLock { state -> ((@Sendable (LinkEvent) -> Void)?, UInt64, UInt64, UInt64) in
            let s = state.nextHealthSeq
            state.nextHealthSeq &+= 1
            let r = state.nextRx
            state.nextRx &+= 25
            return (state.onEvent, s, state.lastSentStateSeq, r)
        }
        cb?(.control(.health(seq: seq, ack: ack, rx: rx, selected: true, output: true)))
    }
}

private final class PostMergeRTCLinkFactoryFake: SenderRTCLinkCreating, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<PostMergeRTCLinkFake?>(initialState: nil)

    var latestLink: PostMergeRTCLinkFake? {
        lock.withLock { $0 }
    }

    func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
        let link = PostMergeRTCLinkFake(id: id, boundary: boundary)
        lock.withLock { $0 = link }
        return link
    }
}

@MainActor
private final class PostMergeLiveActivityDriver: LiveActivityDriving {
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
        let id = "pm-act-\(nextID)"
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
private final class PostMergeAllSurfacesHarness {
    static let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
    static let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
    static let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11)

    let suiteName: String
    let defaults: UserDefaults
    let clock = PostMergeClock()
    let capture = PostMergeCaptureFake()
    let rtcFactory = PostMergeRTCLinkFactoryFake()
    let muteStore = PostMergeMuteStore()
    let liveActivityDriver = PostMergeLiveActivityDriver()
    var isAppActive: Bool = true

    private final class SnapshotGate: @unchecked Sendable {
        struct State {
            var hold: Bool = false
            var held: [SenderRunnerSnapshot] = []
            var downstream: (@Sendable (SenderRunnerSnapshot) -> Void)?
        }
        let lock = OSAllocatedUnfairLock<State>(initialState: State())

        func setHold(_ hold: Bool) {
            lock.withLock { $0.hold = hold }
        }

        func flushAll() {
            let (snaps, downstream) = lock.withLock { state -> ([SenderRunnerSnapshot], (@Sendable (SenderRunnerSnapshot) -> Void)?) in
                let list = state.held
                state.held.removeAll()
                return (list, state.downstream)
            }
            if let downstream {
                for snap in snaps {
                    downstream(snap)
                }
            }
        }
    }

    private let snapshotGate = SnapshotGate()
    let composer: iPadAppComposer

    init(floatingSupported: Bool = true) throws {
        self.suiteName = "do.claude.skymic.postmerge.\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: suiteName)!
        let peer = PeerRecord(
            id: Self.macID,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xAA, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        let store = InMemoryPairingStore()
        try store.replaceLocal(peer)

        let clockRef = self.clock
        let gateRef = self.snapshotGate
        var activeBox: (() -> Bool)?

        self.composer = iPadAppComposer(
            localID: Self.localID,
            localName: "iPad",
            pairingStore: store,
            capture: self.capture,
            signaling: PostMergeSignalingFake(boundary: Self.boundary),
            rtcFactory: self.rtcFactory,
            clock: clockRef,
            alarmScheduler: PostMergeAlarmScheduler(),
            muteStateStore: self.muteStore,
            userDefaults: self.defaults,
            floatingControlFactory: {
                FloatingControlController(isSupported: floatingSupported, nowNs: { clockRef.nowNs() })
            },
            isApplicationActive: { activeBox?() ?? true },
            installSystemMonitors: true,
            startRefreshTimer: false,
            liveActivityDriver: self.liveActivityDriver,
            initialPeerForTesting: peer,
            snapshotObserverInterceptor: { base in
                gateRef.lock.withLock { $0.downstream = base }
                return { snap in
                    let held = gateRef.lock.withLock { state -> Bool in
                        if state.hold {
                            state.held.append(snap)
                            return true
                        }
                        return false
                    }
                    if !held {
                        base(snap)
                    }
                }
            }
        )
        activeBox = { [weak self] in self?.isAppActive ?? true }
    }

    func tearDown() {
        composer.shutdown()
        defaults.removePersistentDomain(forName: suiteName)
    }

    func setHoldSnapshots(_ hold: Bool) {
        snapshotGate.setHold(hold)
    }

    func releaseAndFlushSnapshots() async {
        snapshotGate.setHold(false)
        snapshotGate.flushAll()
        let runnerGen = composer.runner.currentSnapshot().generation
        _ = await waitUntil { self.composer.lastAppliedRunnerMuteOrderForTesting == self.composer.runner.currentSnapshot().muteOrder }
        _ = runnerGen
        await composer.liveActivityManager.flushPendingOperations()
    }

    func waitUntil(
        timeoutSeconds: TimeInterval = 10.0,
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }

    func startLiveSendingSessionWithFloatingWindowOpen() async throws -> (
        floating: FloatingControlController,
        actID: String,
        sessionID: UUID,
        link: PostMergeRTCLinkFake
    ) {
        composer.start()
        let stagedReady = await waitUntil {
            guard let link = self.rtcFactory.latestLink else { return false }
            let st = self.composer.runner.currentSnapshot().machine.state
            return st.wanted && st.capture == .running && st.staged?.id == link.id && st.staged?.committed == true
        }
        XCTAssertTrue(stagedReady, "Capture and staged RTC link must become ready")

        let link = try XCTUnwrap(rtcFactory.latestLink)
        link.bringToActiveAudioPath()
        let stateSent = await waitUntil { link.currentSentStateSeq > 0 }
        XCTAssertTrue(stateSent, "Runner must send initial .state control before health ack")
        link.emitFreshHealth()

        let liveOnUI = await waitUntil {
            self.composer.model.isSending
                && self.composer.liveActivityManager.currentActivityID != nil
                && self.composer.liveActivityManager.currentSessionID != nil
        }
        XCTAssertTrue(liveOnUI, "Connected session must reach live sending with active Live Activity")
        await composer.liveActivityManager.flushPendingOperations()

        composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(composer.floatingControl)
        floating.simulatePiPOpenForTesting(userInitiated: true)
        clock.advanceMs(1_600)
        floating.triggerPostOpenGuardExpiredForTesting()
        link.emitFreshHealth()
        _ = await waitUntil {
            self.composer.model.isSending && floating.isWindowOpen
        }
        await composer.liveActivityManager.flushPendingOperations()

        let actID = try XCTUnwrap(composer.liveActivityManager.currentActivityID)
        let sessionID = try XCTUnwrap(composer.liveActivityManager.currentSessionID)
        return (floating, actID, sessionID, link)
    }

    /// Synchronously drains queued runnerQueue commands without touching snapshot holding.
    func drainRunnerQueue() {
        _ = composer.runner.currentSnapshot()
    }
}

// MARK: - Post-Merge Closure Tests for Review, 2, 3, and 8 (All 4 Surfaces)

@MainActor
final class MuteIntegrationRegressionTests: XCTestCase {

    // MARK: - Stale Unmute From Every Surface Cannot Undo Newer Island Mute (Delayed Snapshots)

    func testStaleUnmuteFromEverySurfaceCannotUndoNewerIslandMuteWithDelayedSnapshots() async throws {
        let h = try PostMergeAllSurfacesHarness()
        defer { h.tearDown() }

        let (floating, actID, sessionID, link) = try await h.startLiveSendingSessionWithFloatingWindowOpen()

        // 1. Mute once -> order1 confirmed and visible across ALL four surfaces.
        h.composer.setMute(true, origin: .appButton)
        let mutedAtOrder1 = await h.waitUntil {
            h.composer.model.muted
                && h.capture.muted
                && h.liveActivityDriver.displayedState(for: actID)?.isMuted == true
        }
        XCTAssertTrue(mutedAtOrder1)
        await h.composer.liveActivityManager.flushPendingOperations()
        let order1 = h.composer.lastAppliedRunnerMuteOrderForTesting
        let islandStateAtOrder1 = try XCTUnwrap(h.liveActivityDriver.displayedState(for: actID))
        let lockScreenStateAtOrder1 = islandStateAtOrder1
        XCTAssertEqual(islandStateAtOrder1.muteOrder, order1)
        XCTAssertEqual(floating.displayState, .muted)

        // 2. Deliberately hold snapshot delivery so App button, Floating window, Dynamic Island,
        //    and Lock Screen all stay on stale order1!
        h.setHoldSnapshots(true)

        // 3. Newer Mute arrives from Dynamic Island (real AppIntent + bridge), advancing authoritative
        //    runner muteOrder to order2 > order1 while all surface snapshots stay delayed at order1!
        _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: true).perform()
        h.drainRunnerQueue()
        let order2 = h.composer.runner.currentSnapshot().muteOrder
        XCTAssertGreaterThan(order2, order1)
        XCTAssertEqual(h.composer.lastAppliedRunnerMuteOrderForTesting, order1, "Snapshots must still be delayed at order1")

        // 4a. Stale App button Unmute (running, order1) MUST be rejected!
        h.composer.setMute(false, origin: .appButton)
        h.drainRunnerQueue()
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Stale App button Unmute must not undo Island Mute")
        XCTAssertTrue(h.capture.muted)

        // 4b. Stale Floating window Play Unmute (order1) MUST be rejected!
        link.emitFreshHealth()
        h.drainRunnerQueue()
        floating.simulatePiPSetPlayingForTesting(true)
        h.drainRunnerQueue()
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Stale Floating window Unmute must not undo Island Mute")
        XCTAssertTrue(h.capture.muted)

        // 4c. Stale Dynamic Island Unmute (foreground, drawn at order1) MUST be rejected on runnerQueue!
        _ = try await SetMuteLiveActivityIntent(
            sessionID: sessionID,
            desiredMuted: false,
            expectedMuteOrder: islandStateAtOrder1.muteOrder
        ).perform()
        h.drainRunnerQueue()
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Stale Dynamic Island Unmute must not undo newer Island Mute")
        XCTAssertTrue(h.capture.muted)

        // 4d. Stale Lock Screen Unmute (backgrounded / locked, drawn at order1) MUST be rejected on runnerQueue!
        h.isAppActive = false
        h.composer.handleDidEnterBackground()
        _ = try await SetMuteLiveActivityIntent(
            sessionID: sessionID,
            desiredMuted: false,
            expectedMuteOrder: lockScreenStateAtOrder1.muteOrder
        ).perform()
        h.drainRunnerQueue()
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Stale Lock Screen Unmute must not undo newer Island Mute")
        XCTAssertTrue(h.capture.muted)

        // 5. Return foreground, release snapshots -> ALL surfaces update to order2, and fresh Unmute succeeds!
        h.isAppActive = true
        h.composer.handleWillEnterForeground()
        h.composer.liveActivityManager.handleForegroundChanged(true)
        await h.releaseAndFlushSnapshots()
        XCTAssertEqual(h.composer.lastAppliedRunnerMuteOrderForTesting, order2)
        let refreshedOrder = try XCTUnwrap(h.liveActivityDriver.displayedState(for: actID)?.muteOrder)
        XCTAssertEqual(refreshedOrder, order2)

        _ = try await SetMuteLiveActivityIntent(
            sessionID: sessionID,
            desiredMuted: false,
            expectedMuteOrder: refreshedOrder
        ).perform()
        let unmutedWithRefreshedOrder = await h.waitUntil {
            !h.capture.muted
                && !h.composer.model.muted
                && !h.composer.runner.currentSnapshot().machine.state.muted
                && h.liveActivityDriver.displayedState(for: actID)?.isMuted == false
        }
        XCTAssertTrue(unmutedWithRefreshedOrder, "Fresh Unmute carrying refreshed order2 must unmute capture")

        // Re-mute before stopping so step 6 verifies stopped-state delayed-snapshot App button Unmute from muted.
        h.composer.setMute(true, origin: .appButton)
        let remutedBeforeStop = await h.waitUntil { h.capture.muted && h.composer.model.muted }
        XCTAssertTrue(remutedBeforeStop)

        // 6. Stopped-state App button Unmute with delayed snapshot MUST also verify expectedMuteOrder!
        h.composer.stop()
        let stoppedOnUI = await h.waitUntil { !h.composer.model.wanted && h.composer.model.muted }
        XCTAssertTrue(stoppedOnUI)
        let stoppedOrder = h.composer.lastAppliedRunnerMuteOrderForTesting

        h.setHoldSnapshots(true)
        // Newer Mute while stopped advances authoritative muteOrder while App button still sees stoppedOrder.
        h.composer.runner.setMute(true, origin: .appButton)
        h.drainRunnerQueue()
        let newerStoppedOrder = h.composer.runner.currentSnapshot().muteOrder
        XCTAssertGreaterThan(newerStoppedOrder, stoppedOrder)

        // Stale stopped-state App button Unmute carrying stoppedOrder -> REJECTED!
        h.composer.setMute(false, origin: .appButton)
        h.drainRunnerQueue()
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Stale stopped-state App Unmute must be rejected")

        // Deliver fresh snapshot -> stopped-state App button Unmute carrying newerStoppedOrder succeeds!
        await h.releaseAndFlushSnapshots()
        h.composer.setMute(false, origin: .appButton)
        let unmutedStopped = await h.waitUntil { !h.composer.runner.currentSnapshot().machine.state.muted }
        XCTAssertTrue(unmutedStopped, "Fresh stopped-state App Unmute must succeed")
    }

    // MARK: - Closing Floating Window Never Reopens Mic Across Every Surface

    func testClosingFloatingWindowNeverReopensMicAcrossEverySurface() async throws {
        let h = try PostMergeAllSurfacesHarness()
        defer { h.tearDown() }

        let (floating, actID, sessionID, link) = try await h.startLiveSendingSessionWithFloatingWindowOpen()

        // 1. Unmuted -> PiP Pause + immediate Close X within 4 ms: MUST stay muted across ALL 4 surfaces!
        XCTAssertFalse(h.capture.muted)
        floating.simulatePiPSetPlayingForTesting(false)
        h.clock.advanceMs(4)
        floating.simulatePiPWillStopForTesting()
        floating.simulatePiPDidStopForTesting()

        let mutedAfterFastClose = await h.waitUntil {
            h.composer.model.muted
                && h.capture.muted
                && h.muteStore.load().muted
                && h.liveActivityDriver.displayedState(for: actID)?.micState == .muted
        }
        XCTAssertTrue(mutedAfterFastClose, "Pause + 4 ms Close X must stay muted with zero Close restoration")
        XCTAssertFalse(floating.isWindowOpen)
        XCTAssertTrue(h.composer.floatingControlFooterText.contains("Closing the window mutes the microphone."))
        XCTAssertEqual(h.liveActivityDriver.displayedState(for: actID)?.isMuted, true)

        // 1b. Deliberate Pause whose confirmation HAS ALREADY reached the UI (so seenMuteOrder matches
        //     runner muteOrder), followed immediately by Close X -> Close MUST STILL never request Unmute!
        floating.simulatePiPOpenForTesting(userInitiated: true)
        h.clock.advanceMs(1_600)
        floating.triggerPostOpenGuardExpiredForTesting()
        link.emitFreshHealth()
        h.composer.setMute(false, origin: .appButton)
        let liveBeforeConfirmedPauseClose = await h.waitUntil {
            !h.capture.muted && h.composer.model.isSending && floating.displayState == .micOn
        }
        XCTAssertTrue(liveBeforeConfirmedPauseClose)

        floating.simulatePiPSetPlayingForTesting(false)
        let pauseConfirmedBeforeClose = await h.waitUntil {
            h.capture.muted
                && h.composer.model.muted
                && h.composer.lastAppliedRunnerMuteOrderForTesting == h.composer.runner.currentSnapshot().muteOrder
        }
        XCTAssertTrue(pauseConfirmedBeforeClose)
        link.emitFreshHealth()
        h.drainRunnerQueue()
        floating.simulatePiPWillStopForTesting()
        floating.simulatePiPDidStopForTesting()
        h.drainRunnerQueue()
        XCTAssertTrue(h.capture.muted, "Close X after confirmed Pause must never request Unmute")
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted)
        XCTAssertTrue(h.muteStore.load().muted)

        // 2. Deliberate Mute from App button, Dynamic Island, and Lock Screen followed by PiP Pause +
        //    4 ms Close X must NEVER reopen the microphone!
        for surfaceName in ["appButton", "dynamicIsland", "lockScreen"] {
            // Reopen PiP and unmute cleanly.
            floating.simulatePiPOpenForTesting(userInitiated: true)
            h.clock.advanceMs(1_600)
            floating.triggerPostOpenGuardExpiredForTesting()
            link.emitFreshHealth()
            h.composer.setMute(false, origin: .appButton)
            let liveAgain = await h.waitUntil {
                !h.capture.muted
                    && h.composer.model.isSending
                    && h.liveActivityDriver.displayedState(for: actID)?.micState == .live
            }
            XCTAssertTrue(liveAgain, "\(surfaceName): must return live before test")

            // Mute from the surface under test.
            switch surfaceName {
            case "appButton":
                h.composer.setMute(true, origin: .appButton)
            case "dynamicIsland":
                _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: true).perform()
            case "lockScreen":
                h.isAppActive = false
                h.composer.handleDidEnterBackground()
                _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: true).perform()
            default:
                XCTFail("Unknown surface")
            }

            // Immediately fire PiP Pause + 4 ms Close X.
            floating.simulatePiPSetPlayingForTesting(false)
            h.clock.advanceMs(4)
            floating.simulatePiPWillStopForTesting()
            floating.simulatePiPDidStopForTesting()
            h.drainRunnerQueue()

            XCTAssertTrue(h.capture.muted, "\(surfaceName): Close X must never reopen muted mic")
            XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted)
            XCTAssertTrue(h.muteStore.load().muted)

            if surfaceName == "lockScreen" {
                h.isAppActive = true
                h.composer.handleWillEnterForeground()
                h.composer.liveActivityManager.handleForegroundChanged(true)
            }
            await h.composer.liveActivityManager.flushPendingOperations()
            let currentActID = try XCTUnwrap(h.composer.liveActivityManager.currentActivityID)
            let stayedMutedOnAllSurfaces = await h.waitUntil {
                h.composer.model.muted && h.liveActivityDriver.displayedState(for: currentActID)?.micState == .muted
            }
            XCTAssertTrue(stayedMutedOnAllSurfaces, "\(surfaceName): App, Island, and Lock Screen must all show muted")
        }

        // 3. Plain programmatic Close without AVKit Pause leaves mute state unchanged (both unmuted & muted).
        floating.simulatePiPOpenForTesting(userInitiated: true)
        h.composer.setMute(false, origin: .appButton)
        let unmutedBeforePlainClose = await h.waitUntil { !h.capture.muted && !h.composer.model.muted }
        XCTAssertTrue(unmutedBeforePlainClose)
        floating.simulatePiPWillStopForTesting()
        floating.simulatePiPDidStopForTesting()
        h.drainRunnerQueue()
        XCTAssertFalse(h.capture.muted, "Plain Close without Pause must keep unmuted mic unmuted")
    }

    // MARK: - Recovered Microphone Without .ended Can Unmute From Every Surface (Keeping Two-Tap)

    func testRecoveredMicrophoneWithoutEndedCanUnmuteFromEverySurfaceKeepingTwoTap() async throws {
        let h = try PostMergeAllSurfacesHarness()
        defer { h.tearDown() }

        let (floating, actID, sessionID, link) = try await h.startLiveSendingSessionWithFloatingWindowOpen()

        func triggerInterruptionAndRecoverWithoutEnded() async throws -> MicLinkActivityAttributes.ContentState {
            h.composer.setMute(true, origin: .appButton)
            let mutedReady = await h.waitUntil { h.composer.model.muted && h.capture.muted }
            XCTAssertTrue(mutedReady)

            // External audio interruption + capture interruption onset (NO `.ended` notification will follow!).
            h.composer.handleAudioInterruptionBegan()
            let gen = h.capture.emitInterruptionOnset()
            h.capture.emitState(.interrupted("Phone call"))

            let interruptedVisible = await h.waitUntil {
                let snap = h.composer.runner.currentSnapshot()
                let displayed = h.liveActivityDriver.displayedState(for: actID)
                return snap.isAudioInterrupted
                    && snap.requiresTwoTapUnmute
                    && displayed?.isUnmuteDisabled == true
            }
            XCTAssertTrue(interruptedVisible, "Interruption must latch audio interruption and disable Live Activity Unmute")

            // While interrupted, Unmute is blocked.
            let staleOrder = h.composer.lastAppliedRunnerMuteOrderForTesting
            _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: false, expectedMuteOrder: staleOrder).perform()
            h.drainRunnerQueue()
            XCTAssertTrue(h.capture.muted)

            // Capture recovers via generation-matched recovery WITHOUT `handleAudioInterruptionEnded()`!
            let seqBeforeRecovery = link.currentSentStateSeq
            h.capture.emitCaptureRecovered(gen: gen)
            h.capture.emitState(.running)
            let captureRunningOnRunner = await h.waitUntil {
                let snap = h.composer.runner.currentSnapshot()
                return snap.machine.state.capture == .running
                    && !snap.isAudioInterrupted
                    && link.currentSentStateSeq > seqBeforeRecovery
            }
            XCTAssertTrue(captureRunningOnRunner, "Capture recovery must reach .running and clear external interruption latch without .ended")
            link.emitFreshHealth()

            let recoveredVisible = await h.waitUntil {
                let snap = h.composer.runner.currentSnapshot()
                let displayed = h.liveActivityDriver.displayedState(for: actID)
                return snap.machine.state.capture == .running
                    && !snap.isAudioInterrupted
                    && snap.requiresTwoTapUnmute
                    && h.composer.model.isAudioPathActiveToMac
                    && !floating.isAudioInterrupted
                    && floating.playEligibility == .needsTwoTapsToUnmute
                    && displayed?.isUnmuteDisabled == false
                    && displayed?.muteOrder == snap.muteOrder
            }
            XCTAssertTrue(recoveredVisible, "Generation-matched recovery must clear latch without .ended while preserving two-tap")
            await h.composer.liveActivityManager.flushPendingOperations()
            return try XCTUnwrap(h.liveActivityDriver.displayedState(for: actID))
        }

        // Surface 1: App button unmutes cleanly after missing-.ended recovery.
        _ = try await triggerInterruptionAndRecoverWithoutEnded()
        h.composer.setMute(false, origin: .appButton)
        let appUnmuted = await h.waitUntil { !h.capture.muted && !h.composer.runner.currentSnapshot().requiresTwoTapUnmute }
        XCTAssertTrue(appUnmuted, "App button must unmute after missing-.ended recovery")

        // Surface 2: Floating window requires TWO taps (two-tap preserved!) and unmutes cleanly on second tap.
        _ = try await triggerInterruptionAndRecoverWithoutEnded()
        link.emitFreshHealth()
        h.drainRunnerQueue()
        // Tap 1: arms two-tap ONLY, must stay muted!
        floating.simulatePiPSetPlayingForTesting(true)
        h.drainRunnerQueue()
        XCTAssertTrue(h.capture.muted, "Outstanding two-tap requirement must stay enforced after missing-.ended recovery")
        XCTAssertTrue(floating.isUnmuteArmed)
        // Tap 2 after 400 ms: unmutes cleanly!
        h.clock.advanceMs(400)
        link.emitFreshHealth()
        h.drainRunnerQueue()
        floating.simulatePiPSetPlayingForTesting(true)
        let floatingUnmuted = await h.waitUntil { !h.capture.muted && !h.composer.runner.currentSnapshot().requiresTwoTapUnmute }
        XCTAssertTrue(floatingUnmuted, "Floating window two-tap Play must unmute after missing-.ended recovery")

        // Surface 3: Dynamic Island (foreground) unmutes cleanly with its displayed muteOrder.
        let islandDisplayed = try await triggerInterruptionAndRecoverWithoutEnded()
        _ = try await SetMuteLiveActivityIntent(
            sessionID: sessionID,
            desiredMuted: false,
            expectedMuteOrder: islandDisplayed.muteOrder
        ).perform()
        let islandUnmuted = await h.waitUntil { !h.capture.muted && !h.composer.runner.currentSnapshot().requiresTwoTapUnmute }
        XCTAssertTrue(islandUnmuted, "Dynamic Island must unmute after missing-.ended recovery")

        // Surface 4: Lock Screen (backgrounded / locked) unmutes cleanly with its displayed muteOrder.
        let lockScreenDisplayed = try await triggerInterruptionAndRecoverWithoutEnded()
        h.isAppActive = false
        h.composer.handleDidEnterBackground()
        _ = try await SetMuteLiveActivityIntent(
            sessionID: sessionID,
            desiredMuted: false,
            expectedMuteOrder: lockScreenDisplayed.muteOrder
        ).perform()
        let lockScreenUnmuted = await h.waitUntil { !h.capture.muted && !h.composer.runner.currentSnapshot().requiresTwoTapUnmute }
        XCTAssertTrue(lockScreenUnmuted, "Lock Screen must unmute after missing-.ended recovery")

        // Also verify Stop -> Start without `.ended` clears latch while keeping two-tap and allows Unmute!
        h.isAppActive = true
        h.composer.handleWillEnterForeground()
        h.composer.liveActivityManager.handleForegroundChanged(true)
        h.composer.setMute(true, origin: .appButton)
        _ = await h.waitUntil { h.composer.model.muted && h.capture.muted }
        h.composer.handleAudioInterruptionBegan()
        _ = h.capture.emitInterruptionOnset()
        h.capture.emitState(.interrupted("Siri"))
        _ = await h.waitUntil { h.composer.runner.currentSnapshot().isAudioInterrupted }

        h.composer.stop()
        _ = await h.waitUntil { !h.composer.runner.currentSnapshot().machine.state.wanted }
        h.composer.start()
        let restarted = await h.waitUntil {
            let snap = h.composer.runner.currentSnapshot()
            return snap.machine.state.wanted
                && snap.machine.state.captureStarted
                && snap.machine.state.capture == .running
                && !snap.isAudioInterrupted
                && snap.requiresTwoTapUnmute
                && h.composer.liveActivityManager.currentSessionID != nil
        }
        XCTAssertTrue(restarted, "New successful Start must clear latch without .ended while preserving two-tap")
        let newSessionID = try XCTUnwrap(h.composer.liveActivityManager.currentSessionID)
        let newActID = try XCTUnwrap(h.composer.liveActivityManager.currentActivityID)
        let newDisplayed = await h.waitUntil {
            let d = h.liveActivityDriver.displayedState(for: newActID)
            return d?.isMuted == true && d?.isUnmuteDisabled == false
        }
        XCTAssertTrue(newDisplayed)
        let orderAfterRestart = try XCTUnwrap(h.liveActivityDriver.displayedState(for: newActID)?.muteOrder)
        _ = try await SetMuteLiveActivityIntent(
            sessionID: newSessionID,
            desiredMuted: false,
            expectedMuteOrder: orderAfterRestart
        ).perform()
        let unmutedAfterRestart = await h.waitUntil { !h.capture.muted && !h.composer.runner.currentSnapshot().requiresTwoTapUnmute }
        XCTAssertTrue(unmutedAfterRestart, "Island/Lock Screen Unmute must succeed after Stop/Start missing-.ended recovery")
    }

    // MARK: - Production Release Wiring & FloatingControlHandle Across Every Surface

    func testProductionWiringAndFloatingControlHandleAcrossEverySurface() async throws {
        // 1. Concrete `FloatingControlController` (matching Release `FloatingControlHandle = FloatingControlController`)
        //    drives `FloatingControlWindowAdapter` cleanly with zero `FloatingControlDriving` indirection.
        let supportedController = FloatingControlController(isSupported: true)
        let supportedAdapter = FloatingControlWindowAdapter(driver: supportedController)
        XCTAssertFalse(supportedAdapter.isFloatingWindowSupported, "Disabled controller must hide Floating window button")
        XCTAssertFalse(supportedAdapter.requestOpenFloatingWindow())
        supportedController.isEnabled = true
        XCTAssertTrue(supportedAdapter.isFloatingWindowSupported, "Enabled + supported concrete controller must expose Floating window button")

        let unsupportedController = FloatingControlController(isSupported: false)
        unsupportedController.isEnabled = true
        let unsupportedAdapter = FloatingControlWindowAdapter(driver: unsupportedController)
        XCTAssertFalse(unsupportedAdapter.isFloatingWindowSupported, "Unsupported concrete controller must hide Floating window button")
        XCTAssertFalse(unsupportedAdapter.requestOpenFloatingWindow())

        // 2. End-to-end production async DispatchQueue runner + concrete FloatingControlController +
        //    LiveActivityIntentBridge across App button, Floating window, Dynamic Island, and Lock Screen
        //    (using zero sync test seams, zero HeadlessDisabledLiveActivityDriver, and zero Close-restore tokens).
        let h = try PostMergeAllSurfacesHarness(floatingSupported: true)
        defer { h.tearDown() }

        let (floating, actID, sessionID, link) = try await h.startLiveSendingSessionWithFloatingWindowOpen()
        XCTAssertTrue(h.composer.floatingControl === floating, "Composer must hold concrete FloatingControlController")
        XCTAssertEqual(h.liveActivityDriver.displayedState(for: actID)?.showFloatingWindowButton, true)

        // App button mute & unmute on production async runnerQueue.
        h.composer.setMute(true, origin: .appButton)
        let appMuted = await h.waitUntil { h.capture.muted && h.composer.model.muted }
        XCTAssertTrue(appMuted)
        h.composer.setMute(false, origin: .appButton)
        let appUnmuted = await h.waitUntil { !h.capture.muted && !h.composer.model.muted }
        XCTAssertTrue(appUnmuted)

        // Floating window Pause (mute) & Play (unmute) on production async runnerQueue.
        floating.simulatePiPSetPlayingForTesting(false)
        let pipMuted = await h.waitUntil { h.capture.muted && h.composer.model.muted }
        XCTAssertTrue(pipMuted)
        link.emitFreshHealth()
        floating.simulatePiPSetPlayingForTesting(true)
        let pipUnmuted = await h.waitUntil { !h.capture.muted && !h.composer.model.muted }
        XCTAssertTrue(pipUnmuted)

        // Dynamic Island (foreground) Mute & Unmute via real AppIntent + bridge -> production async runnerQueue.
        _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: true).perform()
        let islandMuted = await h.waitUntil {
            h.capture.muted && h.liveActivityDriver.displayedState(for: actID)?.isMuted == true
        }
        XCTAssertTrue(islandMuted)
        let islandOrder = try XCTUnwrap(h.liveActivityDriver.displayedState(for: actID)?.muteOrder)
        _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: false, expectedMuteOrder: islandOrder).perform()
        let islandUnmuted = await h.waitUntil {
            !h.capture.muted && h.liveActivityDriver.displayedState(for: actID)?.isMuted == false
        }
        XCTAssertTrue(islandUnmuted)

        // Lock Screen (backgrounded) Mute & Unmute via real AppIntent + bridge -> production async runnerQueue.
        h.isAppActive = false
        h.composer.handleDidEnterBackground()
        _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: true).perform()
        let lockMuted = await h.waitUntil {
            h.capture.muted && h.liveActivityDriver.displayedState(for: actID)?.isMuted == true
        }
        XCTAssertTrue(lockMuted)
        let lockOrder = try XCTUnwrap(h.liveActivityDriver.displayedState(for: actID)?.muteOrder)
        _ = try await SetMuteLiveActivityIntent(sessionID: sessionID, desiredMuted: false, expectedMuteOrder: lockOrder).perform()
        let lockUnmuted = await h.waitUntil {
            !h.capture.muted && h.liveActivityDriver.displayedState(for: actID)?.isMuted == false
        }
        XCTAssertTrue(lockUnmuted)
    }
}
