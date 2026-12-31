// SPDX-License-Identifier: MIT
import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os
import SwiftUI
import UIKit
import XCTest
@testable import MicLink

// MARK: - Deterministic Test Doubles for Connected App + Floating Control

private final class FloatingTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentNs: UInt64

    init(startNs: UInt64 = 1_000_000_000) {
        self.currentNs = startNs
    }

    func nowNs() -> UInt64 {
        lock.withLock { currentNs }
    }

    func nowMs() -> UInt64 {
        lock.withLock { currentNs / 1_000_000 }
    }

    func advanceNs(_ deltaNs: UInt64) {
        lock.withLock { currentNs &+= deltaNs }
    }

    func advanceMs(_ deltaMs: UInt64) {
        advanceNs(deltaMs * 1_000_000)
    }

    func setNs(_ value: UInt64) {
        lock.withLock { currentNs = value }
    }
}

private final class FloatingTestAlarmScheduler: AlarmScheduling, @unchecked Sendable {
    struct Entry {
        let scheduled: ScheduledAlarm
        let onWake: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var entries: [ScheduledAlarm: Entry] = [:]

    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {
        let key = ScheduledAlarm(epoch: epoch, alarm: alarm)
        lock.withLock {
            entries[key] = Entry(scheduled: key, onWake: onWake)
        }
    }

    func cancel(epoch: UInt64, alarm: Alarm) {
        let key = ScheduledAlarm(epoch: epoch, alarm: alarm)
        lock.withLock {
            _ = entries.removeValue(forKey: key)
        }
    }

    func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm] {
        lock.withLock {
            let due = entries.keys
                .filter { $0.alarm.dueMs <= nowMs }
                .sorted { lhs, rhs in
                    if lhs.alarm.dueMs != rhs.alarm.dueMs { return lhs.alarm.dueMs < rhs.alarm.dueMs }
                    if lhs.alarm.token != rhs.alarm.token { return lhs.alarm.token < rhs.alarm.token }
                    return lhs.epoch < rhs.epoch
                }
            for k in due {
                entries.removeValue(forKey: k)
            }
            return due
        }
    }

    func fireNextDue(clock: FloatingTestClock) -> Bool {
        let next: Entry? = lock.withLock {
            entries.values.sorted { lhs, rhs in
                if lhs.scheduled.alarm.dueMs != rhs.scheduled.alarm.dueMs {
                    return lhs.scheduled.alarm.dueMs < rhs.scheduled.alarm.dueMs
                }
                return lhs.scheduled.alarm.token < rhs.scheduled.alarm.token
            }.first
        }
        guard let next else { return false }
        let dueNs = next.scheduled.alarm.dueMs * 1_000_000
        if clock.nowNs() < dueNs {
            clock.setNs(dueNs)
        }
        next.onWake()
        return true
    }

    func cancelAll() {
        lock.withLock { entries.removeAll() }
    }
}

private final class FloatingLinkedCaptureFake: SenderCaptureDriving, @unchecked Sendable {
    private let lock = NSLock()
    var onState: (@MainActor @Sendable (CaptureState) -> Void)?
    var onInterruptionOnset: (@Sendable (UInt64) -> Void)?
    var onCaptureRecovered: (@Sendable (UInt64) -> Void)?
    private var interruptionGen: UInt64 = 0
    private var _muted: Bool = false
    private var _levelDBFS: Float = -18.0
    var isSimulatorToneEnabled: Bool = true
    var autoEmitRunningOnStart: Bool = true

    private(set) var startCount: Int = 0
    private(set) var stopCount: Int = 0
    private(set) var mutedAtStart: [Bool] = []
    private(set) var mutedHistory: [Bool] = []

    var muted: Bool {
        get { lock.withLock { _muted } }
        set {
            lock.withLock {
                _muted = newValue
                mutedHistory.append(newValue)
            }
        }
    }

    var levelDBFS: Float {
        get { lock.withLock { _levelDBFS } }
        set { lock.withLock { _levelDBFS = newValue } }
    }

    func setAppActive(_ active: Bool) {}

    func start(_ settings: CaptureSettings) throws {
        let (cb, autoRun): ((@MainActor @Sendable (CaptureState) -> Void)?, Bool) = lock.withLock {
            startCount += 1
            mutedAtStart.append(_muted)
            return (onState, autoEmitRunningOnStart)
        }
        if autoRun, let cb {
            Task { @MainActor in
                cb(.running)
            }
        }
    }

    func apply(_ settings: CaptureSettings) {}
    func retryNow() {}

    func stop() {
        lock.withLock { stopCount += 1 }
    }

    func emitState(_ state: CaptureState) {
        let cb = lock.withLock { onState }
        if let cb {
            Task { @MainActor in
                cb(state)
            }
        }
    }

    func emitInterruptionOnsetOnly() {
        let (cb, gen) = lock.withLock { () -> ((@Sendable (UInt64) -> Void)?, UInt64) in
            interruptionGen &+= 1
            return (onInterruptionOnset, interruptionGen)
        }
        cb?(gen)
    }

    func emitCaptureRecovered(gen: UInt64? = nil) {
        let (cb, resolvedGen) = lock.withLock { (onCaptureRecovered, gen ?? interruptionGen) }
        cb?(resolvedGen)
    }
}

private final class FloatingLinkedSignalingChannelFake: SenderSignalingChannelHandle, @unchecked Sendable {
    let boundary: LinkBoundary
    let answerSDP: Data
    var negotiateHandler: (@Sendable (UUID, Data) async -> Result<Data, SignalFailure>)?

    init(
        boundary: LinkBoundary,
        answerSDP: Data = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8),
        negotiateHandler: (@Sendable (UUID, Data) async -> Result<Data, SignalFailure>)? = nil
    ) {
        self.boundary = boundary
        self.answerSDP = answerSDP
        self.negotiateHandler = negotiateHandler
    }

    func negotiate(session: UUID, offerSDP: Data, timeoutMs: UInt64) async -> Result<Data, SignalFailure> {
        if let negotiateHandler {
            return await negotiateHandler(session, offerSDP)
        }
        return .success(answerSDP)
    }

    func close() async {}
}

private final class FloatingLinkedSignalingFake: SenderSignalingClientDriving, @unchecked Sendable {
    let boundary: LinkBoundary
    private let lock = NSLock()
    var openHandler: (@Sendable (PeerRecord, SignalingOpenHandle) async -> Result<any SenderSignalingChannelHandle, SignalFailure>)?

    init(boundary: LinkBoundary) {
        self.boundary = boundary
    }

    func openSession(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore,
        timeoutMs: UInt64,
        handle: SignalingOpenHandle
    ) async -> Result<any SenderSignalingChannelHandle, SignalFailure> {
        if let handler = lock.withLock({ openHandler }) {
            return await handler(peer, handle)
        }
        return .success(FloatingLinkedSignalingChannelFake(boundary: boundary))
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

private final class FloatingLinkedRTCLinkFake: SenderRTCLinkHandle, @unchecked Sendable {
    let id: UUID
    let boundary: LinkBoundary
    private let lock = NSLock()
    var onEvent: (@Sendable (LinkEvent) -> Void)?
    var lastStatistics: RTCStatisticsSnapshot?
    var lastNegotiatedCodec: NegotiatedAudioCodec?

    private(set) var gateHistory: [Bool] = []
    private(set) var sentControls: [Control] = []
    private(set) var closedReasons: [SignalFailure] = []
    var onSendControl: (@Sendable (FloatingLinkedRTCLinkFake, Control) -> Void)?

    init(id: UUID, boundary: LinkBoundary) {
        self.id = id
        self.boundary = boundary
    }

    func prepareOffer() async -> Result<Data, SignalFailure> {
        .success(Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8))
    }

    func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure> {
        .success(())
    }

    func setGate(_ open: Bool) {
        lock.withLock { gateHistory.append(open) }
    }

    func sendControl(_ control: Control) -> Bool {
        let hook = lock.withLock { () -> (@Sendable (FloatingLinkedRTCLinkFake, Control) -> Void)? in
            sentControls.append(control)
            return onSendControl
        }
        hook?(self, control)
        return true
    }

    func recheckBoundary() {}

    func close(reason: SignalFailure) {
        lock.withLock { closedReasons.append(reason) }
    }

    func emit(_ event: LinkEvent) {
        let cb = lock.withLock { onEvent }
        cb?(event)
    }
}

private final class FloatingLinkedRTCLinkFactoryFake: SenderRTCLinkCreating, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var createdLinks: [FloatingLinkedRTCLinkFake] = []
    var onCreate: (@Sendable (FloatingLinkedRTCLinkFake) -> Void)?

    var latestLink: FloatingLinkedRTCLinkFake? {
        lock.withLock { createdLinks.last }
    }

    func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
        let link = FloatingLinkedRTCLinkFake(id: id, boundary: boundary)
        let hook = lock.withLock { () -> (@Sendable (FloatingLinkedRTCLinkFake) -> Void)? in
            createdLinks.append(link)
            return onCreate
        }
        hook?(link)
        return link
    }
}

@MainActor
private final class StubVideoFrameSink: FloatingVideoFrameSink {
    var isReadyForMoreMediaData: Bool = true
    var needsFlush: Bool = false
    var isFailed: Bool = false
    var failOnNextEnqueue: Bool = false

    var enqueuedCount: Int = 0
    var flushCount: Int = 0
    var flushRemovingImageCount: Int = 0
    var requestReadyCount: Int = 0
    var stopRequestingCount: Int = 0
    var readinessCallback: (@Sendable () -> Void)?

    func flush(removingDisplayedImage: Bool) {
        flushCount += 1
        if removingDisplayedImage {
            flushRemovingImageCount += 1
        }
        needsFlush = false
        isFailed = false
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        enqueuedCount += 1
        if failOnNextEnqueue {
            failOnNextEnqueue = false
            isFailed = true
        }
    }

    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {
        requestReadyCount += 1
        readinessCallback = block
    }

    func stopRequestingMediaData() {
        stopRequestingCount += 1
        readinessCallback = nil
    }

    func simulateBecomeReady() {
        isReadyForMoreMediaData = true
        let cb = readinessCallback
        cb?()
    }
}

/// Real `iPadAppComposer` + `SenderEffectRunner` + `SenderMachine` + `MuteStateStore` test harness
/// with an optional real `ReceiverMachine` acting as the simulated Mac over an in-memory link.
@MainActor
private final class ConnectedFloatingHarness {
    let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
    let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
    let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11)
    let peer: PeerRecord
    let store: InMemoryPairingStore
    let capture: FloatingLinkedCaptureFake
    let signaling: FloatingLinkedSignalingFake
    let rtcFactory: FloatingLinkedRTCLinkFactoryFake
    let clock: FloatingTestClock
    let alarmScheduler: FloatingTestAlarmScheduler
    let suiteName: String
    let userDefaults: UserDefaults
    let muteStateStore: MuteStateStore
    let frameSink: StubVideoFrameSink
    let composer: iPadAppComposer

    private(set) var floatingFactoryCallCount: Int = 0
    private var nextHealthSeq: UInt64 = 1
    private var nextRxPackets: UInt64 = 10

    // Simulated Mac receiver (real ReceiverMachine)
    private nonisolated(unsafe) let receiverLock = NSLock()
    private nonisolated(unsafe) var receiverMachine: ReceiverMachine?
    private nonisolated(unsafe) var receiverLinkID: UUID?
    private nonisolated(unsafe) var receiverEpoch: UInt64 = 0
    private nonisolated(unsafe) var receiverBoundSenderLink: FloatingLinkedRTCLinkFake?

    init(
        suiteName: String? = nil,
        peer: PeerRecord? = nil,
        isSupported: Bool = true,
        isApplicationActive: @escaping @MainActor () -> Bool = { true },
        requestRecordPermission: (@Sendable () async -> Bool)? = nil,
        checkRecordPermissionStatus: (@Sendable () -> CapturePermission)? = nil,
        simulatorToneEnabled: Bool = true,
        autoEmitRunningOnStart: Bool = true,
        startClockNs: UInt64 = 1_000_000_000,
        enableSimulatedMacReceiver: Bool = false,
        snapshotObserverInterceptor: ((@escaping @Sendable (SenderRunnerSnapshot) -> Void) -> @Sendable (SenderRunnerSnapshot) -> Void)? = nil
    ) throws {
        let resolvedSuite = suiteName ?? "do.claude.skymic.floating.\(UUID().uuidString)"
        self.suiteName = resolvedSuite
        let defaults = UserDefaults(suiteName: resolvedSuite)!
        self.userDefaults = defaults
        self.muteStateStore = MuteStateStore(userDefaults: defaults)

        let resolvedPeer = peer ?? PeerRecord(
            id: macID,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        self.peer = resolvedPeer
        self.store = InMemoryPairingStore()
        try self.store.replaceLocal(resolvedPeer)

        self.capture = FloatingLinkedCaptureFake()
        self.capture.isSimulatorToneEnabled = simulatorToneEnabled
        self.capture.autoEmitRunningOnStart = autoEmitRunningOnStart
        self.signaling = FloatingLinkedSignalingFake(boundary: boundary)
        self.rtcFactory = FloatingLinkedRTCLinkFactoryFake()
        self.clock = FloatingTestClock(startNs: startClockNs)
        self.alarmScheduler = FloatingTestAlarmScheduler()
        self.frameSink = StubVideoFrameSink()

        var factoryCountBox: (() -> Void)?
        let clockRef = self.clock
        let sinkRef = self.frameSink
        self.composer = iPadAppComposer(
            localID: localID,
            localName: "iPad Pro",
            pairingStore: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarmScheduler,
            muteStateStore: muteStateStore,
            userDefaults: defaults,
            floatingControlFactory: {
                factoryCountBox?()
                return FloatingControlController(
                    isSupported: isSupported,
                    nowNs: { clockRef.nowNs() },
                    frameSink: sinkRef
                )
            },
            isApplicationActive: isApplicationActive,
            requestRecordPermission: requestRecordPermission,
            checkRecordPermissionStatus: checkRecordPermissionStatus,
            installSystemMonitors: false,
            startRefreshTimer: false,
            snapshotObserverInterceptor: snapshotObserverInterceptor
        )
        factoryCountBox = { [weak self] in
            self?.floatingFactoryCallCount += 1
        }

        if enableSimulatedMacReceiver {
            setupSimulatedMacReceiver()
        }
    }

    func shutdown(clearSuite: Bool = true) {
        composer.shutdown()
        if clearSuite {
            userDefaults.removePersistentDomain(forName: suiteName)
        }
    }

    func waitUntilMain(
        timeoutSeconds: TimeInterval = 15.0,
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }

    func waitUntilLoadedPeer() async -> Bool {
        await waitUntilMain {
            self.composer.currentPeer?.revision == self.peer.revision
                && self.composer.runner.currentSnapshot().machine.state.revision == self.peer.revision
        }
    }

    func assertLoadedPeer(file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await waitUntilLoadedPeer()
        XCTAssertTrue(ok, "Timed out waiting for peer credential to load", file: file, line: line)
    }

    func assertEventually(
        _ message: String = "Timed out waiting for expected state",
        timeoutSeconds: TimeInterval = 15.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: @MainActor () -> Bool
    ) async {
        let ok = await waitUntilMain(timeoutSeconds: timeoutSeconds, predicate)
        XCTAssertTrue(ok, message, file: file, line: line)
    }

    /// Moves the clock past the 1,500 ms post-open guard while audio keeps arriving, as on a live connection.
    ///
    /// One 1,600 ms jump would exceed the 1,500 ms audio limit. Whenever the app looked at its state between the jump
    /// and the next audio report, it correctly treated the audio as lost, disarmed Play and asked for two taps.
    /// Two short steps never reach the limit; applying the state right after each step forces that worst timing.
    func advancePastPostOpenGuard(
        file: StaticString = #filePath,
        line: UInt = #line,
        reportAudio: @MainActor () -> Void
    ) async {
        for _ in 0..<2 {
            clock.advanceMs(800)
            composer.applyRunnerSnapshot(composer.runner.currentSnapshot())
            reportAudio()
            await assertFreshAudioApplied(file: file, line: line)
        }
    }

    /// Waits until audio reported after the last clock step has reached the app model and the floating window.
    func assertFreshAudioApplied(file: StaticString = #filePath, line: UInt = #line) async {
        let jumpMs = clock.nowMs()
        await assertEventually("Fresh audio report did not reach the app", file: file, line: line) {
            // Read the state the app has applied: every `runner.currentSnapshot()` call uses up a generation number.
            guard let lastAudio = self.composer.lastRunnerSnapshot.machine.state.active?.lastAudio else { return false }
            return lastAudio >= jumpMs
                && self.composer.model.isAudioPathActiveToMac
                && self.composer.floatingControl?.displayState != .paused
        }
    }

    func requireLink(
        selected: Bool = true,
        outputAvailable: Bool = true,
        linkIndex: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> FloatingLinkedRTCLinkFake {
        let link = await bringLinkToActiveAudioPath(
            selected: selected,
            outputAvailable: outputAvailable,
            linkIndex: linkIndex
        )
        return try XCTUnwrap(link, "Failed to bring simulated link to active state", file: file, line: line)
    }

    /// Drives the latest sender link to verified + channelOpen + fresh health from Mac,
    /// reaching `isAudioPathActiveToMac == true` (`MIC ON` when unmuted, `MUTED` when muted).
    @discardableResult
    func bringLinkToActiveAudioPath(
        selected: Bool = true,
        outputAvailable: Bool = true,
        linkIndex: Int? = nil
    ) async -> FloatingLinkedRTCLinkFake? {
        let expectedMinCount = (linkIndex ?? 0) + 1
        let hasLink = await waitUntilMain {
            self.rtcFactory.createdLinks.count >= expectedMinCount
        }
        guard hasLink else { return nil }
        let link = linkIndex.map { rtcFactory.createdLinks[$0] } ?? rtcFactory.latestLink!

        // Wait until SenderMachine has committed Answer on this link (phase == .verifying).
        let readyForVerify = await waitUntilMain {
            let st = self.composer.runner.currentSnapshot().machine.state
            return st.staged?.id == link.id && st.staged?.committed == true
        }
        guard readyForVerify else { return nil }

        if receiverMachine != nil {
            attachLinkToSimulatedMacReceiver(link, outputAvailable: outputAvailable)
            _ = await waitUntilSentStateSeq(on: link)
            deliverSimulatedAudioPacketsToMac(count: 25)
        } else {
            link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
            link.emit(.channelOpen)
            let ackSeq: UInt64 = await waitUntilSentStateSeq(on: link)
            let seq = nextHealthSeq
            nextHealthSeq += 1
            let rx = nextRxPackets
            nextRxPackets += 25
            link.emit(.control(.health(seq: seq, ack: ackSeq, rx: rx, selected: selected, output: outputAvailable)))
        }

        if selected && outputAvailable {
            _ = await waitUntilMain {
                self.composer.model.isAudioPathActiveToMac
                    && self.composer.runner.currentSnapshot().machine.state.active?.id == link.id
            }
        }
        return link
    }

    func sendFreshHealth(on link: FloatingLinkedRTCLinkFake, selected: Bool = true, output: Bool = true) {
        let ackSeq: UInt64 = link.sentControls.compactMap { ctrl -> UInt64? in
            if case let .state(seq, _, _, _, _) = ctrl { return seq }
            return nil
        }.max() ?? 0
        let seq = nextHealthSeq
        nextHealthSeq += 1
        let rx = nextRxPackets
        nextRxPackets += 25
        link.emit(.control(.health(seq: seq, ack: ackSeq, rx: rx, selected: selected, output: output)))
    }

    private func waitUntilSentStateSeq(on link: FloatingLinkedRTCLinkFake) async -> UInt64 {
        _ = await waitUntilMain {
            link.sentControls.contains {
                if case .state = $0 { return true }
                return false
            }
        }
        return link.sentControls.compactMap { ctrl -> UInt64? in
            if case let .state(seq, _, _, _, _) = ctrl { return seq }
            return nil
        }.max() ?? 0
    }

    // MARK: - Simulated Mac Receiver (`ReceiverMachine`)

    private func setupSimulatedMacReceiver() {
        var rx = ReceiverMachine()
        let bootEffects = rx.step(.boot(47611), nowMs: clock.nowMs(), newID: UUID.init)
        for eff in bootEffects {
            if case let .listen(token, _) = eff {
                _ = rx.step(
                    .listener(
                        token: token,
                        .listening(
                            address: boundary.localAddress,
                            index: boundary.localInterfaceIndex,
                            port: 47611
                        ),
                        invalidLinks: []
                    ),
                    nowMs: clock.nowMs(),
                    newID: UUID.init
                )
            }
        }
        _ = rx.step(.credential(active: peer.revision), nowMs: clock.nowMs(), newID: UUID.init)
        receiverLock.withLock {
            self.receiverMachine = rx
        }
    }

    private func attachLinkToSimulatedMacReceiver(
        _ senderLink: FloatingLinkedRTCLinkFake,
        outputAvailable: Bool
    ) {
        let rxLinkID = UUID()
        let sessionID = UUID()
        let ticket = UUID()
        let offerSDP = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)
        let answerSDP = Data("v=0\r\no=- 2 2 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)
        let nowMs = clock.nowMs()

        let outboundFromMac: [Control] = receiverLock.withLock {
            guard var rx = self.receiverMachine else { return [] }
            var toSender: [Control] = []

            func drain(_ effects: [Effect]) {
                for eff in effects {
                    switch eff {
                    case let .output(token, running):
                        if running {
                            let st: OutputState = outputAvailable ? .running : .deviceMissing
                            let more = rx.step(.output(token: token, st), nowMs: nowMs, newID: UUID.init)
                            drain(more)
                        }
                    case let .link(_, _, .send(ctrl)):
                        toSender.append(ctrl)
                    default:
                        break
                    }
                }
            }

            let offerEff = rx.step(
                .offer(
                    id: rxLinkID,
                    ticket: ticket,
                    peer: localID,
                    revision: peer.revision,
                    session: sessionID,
                    boundary: boundary,
                    sdp: offerSDP
                ),
                nowMs: nowMs,
                newID: UUID.init
            )
            drain(offerEff)
            let ep = rx.state.epoch
            drain(rx.step(.link(epoch: ep, id: rxLinkID, .created(.success(()))), nowMs: nowMs, newID: UUID.init))
            drain(rx.step(.link(epoch: ep, id: rxLinkID, .answerReady(ticket: ticket, revision: peer.revision, .success(answerSDP))), nowMs: nowMs, newID: UUID.init))
            drain(rx.step(.replied(id: rxLinkID, ticket: ticket, .success(())), nowMs: nowMs, newID: UUID.init))
            drain(rx.step(.link(epoch: ep, id: rxLinkID, .transport(iceConnected: true, dtlsConnected: true, selected: boundary)), nowMs: nowMs, newID: UUID.init))
            drain(rx.step(.link(epoch: ep, id: rxLinkID, .channelOpen), nowMs: nowMs, newID: UUID.init))

            self.receiverMachine = rx
            self.receiverLinkID = rxLinkID
            self.receiverEpoch = rx.state.epoch
            self.receiverBoundSenderLink = senderLink
            return toSender
        }

        // Forward every Control sent by iPad's SenderEffectRunner directly into Mac's ReceiverMachine.
        senderLink.onSendControl = { [weak self] link, control in
            self?.deliverControlFromSenderToMac(control, senderLink: link)
        }

        senderLink.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        senderLink.emit(.channelOpen)
        for ctrl in outboundFromMac {
            senderLink.emit(.control(ctrl))
        }
    }

    nonisolated private func deliverControlFromSenderToMac(_ control: Control, senderLink: FloatingLinkedRTCLinkFake) {
        let nowMs = clock.nowMs()
        let outbound: [Control] = receiverLock.withLock {
            guard var rx = self.receiverMachine,
                  let rxID = self.receiverLinkID,
                  self.receiverBoundSenderLink === senderLink
            else { return [] }
            let effects = rx.step(
                .link(epoch: rx.state.epoch, id: rxID, .control(control)),
                nowMs: nowMs,
                newID: UUID.init
            )
            var out: [Control] = []
            for eff in effects {
                if case let .link(_, _, .send(ctrl)) = eff {
                    out.append(ctrl)
                }
            }
            self.receiverMachine = rx
            return out
        }
        for ctrl in outbound {
            senderLink.emit(.control(ctrl))
        }
    }

    func deliverSimulatedAudioPacketsToMac(count: UInt64) {
        let nowMs = clock.nowMs()
        let (senderLink, outbound): (FloatingLinkedRTCLinkFake?, [Control]) = receiverLock.withLock {
            guard var rx = self.receiverMachine,
                  let rxID = self.receiverLinkID,
                  let link = self.receiverBoundSenderLink
            else { return (nil, []) }
            let currentRx = (rx.state.active?.id == rxID ? rx.state.active?.rx : rx.state.staged?.rx) ?? 0
            let effects = rx.step(
                .link(epoch: rx.state.epoch, id: rxID, .packets(currentRx + count)),
                nowMs: nowMs,
                newID: UUID.init
            )
            var out: [Control] = []
            for eff in effects {
                if case let .link(_, _, .send(ctrl)) = eff {
                    out.append(ctrl)
                }
            }
            // If no immediate health was emitted on this packet tick, fire the armed health alarm so
            // the Mac's periodic 500 ms health report reaches the iPad deterministically.
            if !out.contains(where: { if case .health = $0 { return true }; return false }),
               let healthAlarm = rx.state.alarms.first(where: { $0.kind == .health && $0.link == rxID })
            {
                let hEffects = rx.step(.fired(epoch: rx.state.epoch, healthAlarm), nowMs: nowMs, newID: UUID.init)
                for eff in hEffects {
                    if case let .link(_, _, .send(ctrl)) = eff {
                        out.append(ctrl)
                    }
                }
            }
            self.receiverMachine = rx
            return (link, out)
        }
        if let senderLink {
            for ctrl in outbound {
                senderLink.emit(.control(ctrl))
            }
        }
    }

    /// Simulates the Mac removing/revoking pairing in `ReceiverMachine`, which emits `bye("revoked")`
    /// over the simulated link to the iPad!
    func revokePairingOnSimulatedMac() {
        let nowMs = clock.nowMs()
        let (senderLink, outbound): (FloatingLinkedRTCLinkFake?, [Control]) = receiverLock.withLock {
            guard var rx = self.receiverMachine,
                  let link = self.receiverBoundSenderLink
            else { return (nil, []) }
            let effects = rx.step(.credential(active: nil), nowMs: nowMs, newID: UUID.init)
            var out: [Control] = []
            for eff in effects {
                if case let .link(_, _, .send(ctrl)) = eff {
                    out.append(ctrl)
                }
            }
            self.receiverMachine = rx
            return (link, out)
        }
        if let senderLink {
            for ctrl in outbound {
                senderLink.emit(.control(ctrl))
            }
        }
    }

    var simulatedMacActiveMuted: Bool? {
        receiverLock.withLock {
            receiverMachine?.state.active?.muted
        }
    }

    var simulatedMacIsReceiving: Bool {
        receiverLock.withLock {
            guard let active = receiverMachine?.state.active else { return false }
            return active.chosen && active.committed && active.ice && active.dtls && active.selected == active.boundary
        }
    }
}

// MARK: - FloatingControlTests

final class FloatingControlTests: XCTestCase {

    /// Helper that commits rendered frames in pure state-machine tests (mirroring successful enqueue).
    @discardableResult
    private func applyAndCommit(
        _ sm: inout FloatingControlStateMachine,
        input: FloatingControlInput,
        nowNs: UInt64
    ) -> FloatingStateEffects {
        let effects = sm.applyConfirmedInput(input, nowNs: nowNs)
        if let frame = effects.renderFrame {
            _ = sm.handleFrameEnqueued(frame, nowNs: nowNs)
        }
        return effects
    }

    /// Helper opening PiP and advancing past the 1,500 ms post-open guard.
    private func openPiPAndSettle(
        _ sm: inout FloatingControlStateMachine,
        userInitiated: Bool = true,
        openAtNs: UInt64 = 100_000_000
    ) -> UInt64 {
        if userInitiated {
            sm.noteUserInitiatedPiPStart(nowNs: openAtNs)
        }
        _ = sm.handlePiPWillStart(nowNs: openAtNs + 10_000_000)
        _ = sm.handlePiPDidStart(nowNs: openAtNs + 20_000_000)
        return openAtNs + 20_000_000 + FloatingControlStateMachine.postOpenUnmuteGuardNs
    }

    @MainActor
    private func openPiPController(
        _ floating: FloatingControlController,
        userInitiated: Bool = true
    ) -> AVPictureInPictureController {
        let pip = AVPictureInPictureController(
            contentSource: AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: floating.displayLayer,
                playbackDelegate: floating
            )
        )
        if userInitiated {
            floating.noteUserInitiatedPiPStartForTesting()
        }
        floating.pictureInPictureControllerWillStartPictureInPicture(pip)
        floating.pictureInPictureControllerDidStartPictureInPicture(pip)
        return pip
    }

    private func assertEverySentenceAtMost12Words(_ text: String, context: String) {
        let sentences = text
            .components(separatedBy: CharacterSet(charactersIn: ".!?"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        XCTAssertFalse(sentences.isEmpty, "\(context): text must not be empty")
        for sentence in sentences {
            let words = sentence.split(whereSeparator: { $0.isWhitespace })
            XCTAssertLessThanOrEqual(
                words.count,
                12,
                "\(context): sentence has \(words.count) words (> 12): \"\(sentence)\""
            )
        }
    }

    private func assertFooterDoesNotNamePlay(_ text: String, context: String) {
        let match = text.range(of: #"\bplay\b"#, options: [.regularExpression, .caseInsensitive])
        XCTAssertNil(match, "\(context): footer must not name Play while window is not open: \"\(text)\"")
    }

    /// Inspects `FloatingControlController`'s private `pipController` property via Mirror to prove
    /// whether an `AVPictureInPictureController` instance exists.
    @MainActor
    private func hasInternalPiPControllerObject(_ controller: FloatingControlController) -> Bool {
        let mirror = Mirror(reflecting: controller)
        for child in mirror.children where child.label == "pipController" {
            let childMirror = Mirror(reflecting: child.value)
            return !childMirror.children.isEmpty
        }
        return false
    }

    // MARK: - 1. Complete State Mapping Truth Table & Waveform Spec

    func testStateMappingAcrossAllCaptureAndMuteCombinations() {
        var sm = FloatingControlStateMachine(isSupported: true)
        let enableEffects = sm.setEnabled(true, isSupported: true, nowNs: 0)
        if let frame = enableEffects.renderFrame {
            _ = sm.handleFrameEnqueued(frame, nowNs: 0)
        }

        struct Case {
            let capture: FloatingCaptureState
            let muted: Bool
            let level: Double
            let expectedDisplay: FloatingDisplayState
            let expectedLabel: String
            let expectedPaused: Bool
            let expectedSegments: Int
            let expectWaveformEmpty: Bool
        }

        let cases: [Case] = [
            Case(capture: .on, muted: false, level: 0.5, expectedDisplay: .micOn, expectedLabel: "MIC ON", expectedPaused: false, expectedSegments: 6, expectWaveformEmpty: false),
            Case(capture: .on, muted: true, level: 0.9, expectedDisplay: .muted, expectedLabel: "MUTED", expectedPaused: true, expectedSegments: 0, expectWaveformEmpty: true),
            Case(capture: .paused, muted: false, level: 0.8, expectedDisplay: .paused, expectedLabel: "PAUSED", expectedPaused: false, expectedSegments: 0, expectWaveformEmpty: true),
            Case(capture: .paused, muted: true, level: 0.8, expectedDisplay: .paused, expectedLabel: "PAUSED", expectedPaused: true, expectedSegments: 0, expectWaveformEmpty: true),
            Case(capture: .off, muted: false, level: 0.8, expectedDisplay: .off, expectedLabel: "OFF", expectedPaused: true, expectedSegments: 0, expectWaveformEmpty: true),
            Case(capture: .off, muted: true, level: 0.8, expectedDisplay: .off, expectedLabel: "OFF", expectedPaused: true, expectedSegments: 0, expectWaveformEmpty: true),
        ]

        var clock: UInt64 = 1_000_000_000
        for item in cases {
            clock += 1_000_000_000
            let input = FloatingControlInput(captureState: item.capture, muted: item.muted, inputLevel: item.level)
            applyAndCommit(&sm, input: input, nowNs: clock)
            XCTAssertEqual(sm.displayState, item.expectedDisplay)
            XCTAssertEqual(sm.displayState.label, item.expectedLabel)
            XCTAssertEqual(sm.isPlaybackPaused, item.expectedPaused)
            XCTAssertEqual(sm.lastRenderedFrame?.displayState, item.expectedDisplay)
            XCTAssertEqual(sm.lastRenderedFrame?.levelSegments, item.expectedSegments)
            XCTAssertEqual(sm.lastRenderedFrame?.waveformHistory.isEmpty, item.expectWaveformEmpty)
            XCTAssertEqual(sm.lastRenderedFrame?.showTapAgainToUnmute, false)
        }
    }

    func testInputLevelClampingAndNonFiniteSafety() {
        XCTAssertEqual(FloatingControlInput(captureState: .on, muted: false, inputLevel: .nan).inputLevel, 0.0)
        XCTAssertEqual(FloatingControlInput(captureState: .on, muted: false, inputLevel: .infinity).inputLevel, 0.0)
        XCTAssertEqual(FloatingControlInput(captureState: .on, muted: false, inputLevel: -.infinity).inputLevel, 0.0)
        XCTAssertEqual(FloatingControlInput(captureState: .on, muted: false, inputLevel: -0.5).inputLevel, 0.0)
        XCTAssertEqual(FloatingControlInput(captureState: .on, muted: false, inputLevel: 2.5).inputLevel, 1.0)
        XCTAssertEqual(FloatingFrameSpec.quantizedLevelSegments(for: 0.0), 0)
        XCTAssertEqual(FloatingFrameSpec.quantizedLevelSegments(for: 0.01), 0)
        XCTAssertEqual(FloatingFrameSpec.quantizedLevelSegments(for: 0.05), 1)
        XCTAssertEqual(FloatingFrameSpec.quantizedLevelSegments(for: 1.0), FloatingFrameSpec.maxLevelSegments)
    }

    // MARK: - Two-Tap Unmute, 1,500 ms Post-Open Guard (All Opens), Unconditional Mute

    func testPostOpen1500msGuardAppliesToUserOpenAndSystemOpenThenOnePlayUnmutes() {
        for userInitiated in [true, false] {
            var sm = FloatingControlStateMachine(isSupported: true)
            _ = sm.setEnabled(true, isSupported: true, nowNs: 0)

            // Normal startup (.off -> .paused -> .on) while muted must NOT spuriously arm two-tap.
            applyAndCommit(&sm, input: FloatingControlInput(captureState: .paused, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
            applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 100_000_000)
            XCTAssertFalse(sm.requiresTwoTapUnmute, "Initial startup must not require two-tap")

            if userInitiated {
                sm.noteUserInitiatedPiPStart(nowNs: 105_000_000)
            }
            _ = sm.handlePiPWillStart(nowNs: 110_000_000)
            XCTAssertNil(sm.handlePiPSetPlaying(true, nowNs: 115_000_000).requestMuted)

            let didStart = sm.handlePiPDidStart(nowNs: 120_000_000)
            XCTAssertEqual(didStart.callbackAction, "open (guard 1500 ms)")
            XCTAssertEqual(didStart.schedulePostOpenGuardExpiryDelayNs, 1_500_000_000)

            // Play is refused for the entire 1,500 ms (both user-opened AND system-opened).
            for offsetMs: UInt64 in [0, 100, 1_000, 1_499] {
                let ts = 120_000_000 + offsetMs * 1_000_000
                let refused = sm.handlePiPSetPlaying(true, nowNs: ts)
                XCTAssertNil(refused.requestMuted, "Play at +\(offsetMs) ms must be refused (userInitiated=\(userInitiated))")
                XCTAssertFalse(sm.isUnmuteArmed, "Post-open refusal must not arm two-tap")
                XCTAssertEqual(sm.playEligibility(nowNs: ts), .refusedPostOpenGuard)
            }

            // At exact +1,500 ms, one Play is enough when rule (a) does not apply.
            let readyTs: UInt64 = 120_000_000 + 1_500_000_000
            XCTAssertEqual(sm.playEligibility(nowNs: readyTs), .unmuteInOneTap)
            let play = sm.handlePiPSetPlaying(true, nowNs: readyTs)
            XCTAssertEqual(play.requestMuted, false, "One Play after 1,500 ms must unmute (userInitiated=\(userInitiated))")
            XCTAssertNil(play.renderFrame, "Must not speculatively render MIC ON before confirmation")
            XCTAssertEqual(sm.displayState, .muted)
        }
    }

    func testTwoTapAfterInterruptionMediaResetAndSuspensionWithEveryTimingBoundary() {
        enum Trigger: String, CaseIterable {
            case audioInterruption
            case mediaServicesReset
            case pipSuspension
        }

        for trigger in Trigger.allCases {
            for autoPlayDelayMs: UInt64 in [1, 300, 1_500, 5_000, 60_000] {
                var sm = FloatingControlStateMachine(isSupported: true)
                _ = sm.setEnabled(true, isSupported: true, nowNs: 0)
                applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
                var clock = openPiPAndSettle(&sm, userInitiated: true, openAtNs: 100_000_000)
                clock += 500_000_000

                switch trigger {
                case .audioInterruption:
                    _ = sm.handleAudioInterruptionBegan(nowNs: clock)
                    XCTAssertNil(sm.handlePiPSetPlaying(true, nowNs: clock + 50_000_000).requestMuted)
                    XCTAssertFalse(sm.isUnmuteArmed)
                    clock += 200_000_000
                    _ = sm.handleAudioInterruptionEnded(nowNs: clock)
                case .mediaServicesReset:
                    _ = sm.handleMediaServicesReset(nowNs: clock)
                case .pipSuspension:
                    _ = sm.handlePiPSuspendedChanged(true, nowNs: clock)
                    XCTAssertNil(sm.handlePiPSetPlaying(true, nowNs: clock + 50_000_000).requestMuted)
                    XCTAssertFalse(sm.isUnmuteArmed)
                    clock += 200_000_000
                    let resumed = sm.handlePiPSuspendedChanged(false, nowNs: clock)
                    if let f = resumed.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: clock) }
                }

                XCTAssertTrue(sm.requiresTwoTapUnmute, "\(trigger): must require two-tap")
                XCTAssertEqual(sm.playEligibility(nowNs: clock), .needsTwoTapsToUnmute)

                let firstPlayTs = clock + autoPlayDelayMs * 1_000_000
                let firstPlay = sm.handlePiPSetPlaying(true, nowNs: firstPlayTs)
                XCTAssertNil(firstPlay.requestMuted, "\(trigger) at +\(autoPlayDelayMs) ms: single automatic Play must NEVER unmute")
                XCTAssertTrue(sm.isUnmuteArmed)
                XCTAssertEqual(firstPlay.renderFrame?.displayState, .muted)
                XCTAssertEqual(firstPlay.renderFrame?.showTapAgainToUnmute, true)
                XCTAssertEqual(firstPlay.renderFrame?.subtitle, "TAP AGAIN TO UNMUTE")
                XCTAssertEqual(sm.playEligibility(nowNs: firstPlayTs), .tapAgainToUnmute)
                if let f = firstPlay.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: firstPlayTs) }

                XCTAssertNil(sm.handlePiPSetPlaying(true, nowNs: firstPlayTs + 1_000_000).requestMuted)
                XCTAssertNil(sm.handlePiPSetPlaying(true, nowNs: firstPlayTs + 299_000_000).requestMuted)
                XCTAssertTrue(sm.isUnmuteArmed)

                let expiryTs = firstPlayTs + 10_005_000_000
                let expired = sm.handleUnmuteArmTimeoutFired(nowNs: expiryTs)
                XCTAssertFalse(sm.isUnmuteArmed)
                XCTAssertTrue(sm.requiresTwoTapUnmute, "Two-tap requirement persists after 10 s expiry")
                XCTAssertEqual(expired.renderFrame?.displayState, .muted)
                XCTAssertEqual(expired.renderFrame?.showTapAgainToUnmute, false)
                if let f = expired.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: expiryTs) }

                let rearmTs = expiryTs + 1_000_000_000
                let rearm = sm.handlePiPSetPlaying(true, nowNs: rearmTs)
                XCTAssertNil(rearm.requestMuted, "After 10 s expiry, next Play must only arm again")
                XCTAssertTrue(sm.isUnmuteArmed)
                if let f = rearm.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: rearmTs) }

                let unmute300 = sm.handlePiPSetPlaying(true, nowNs: rearmTs + 300_000_000)
                XCTAssertEqual(unmute300.requestMuted, false, "\(trigger): second Play at 300 ms must unmute")
                XCTAssertFalse(sm.isUnmuteArmed)
                XCTAssertTrue(sm.requiresTwoTapUnmute)
                applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5), nowNs: rearmTs + 300_000_000)
                XCTAssertFalse(sm.requiresTwoTapUnmute)
            }
        }

        // Exact 10,000 ms unmutes; 10,001 ms starts again from beginning.
        var sm10 = FloatingControlStateMachine(isSupported: true)
        _ = sm10.setEnabled(true, isSupported: true, nowNs: 0)
        applyAndCommit(&sm10, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
        var t = openPiPAndSettle(&sm10, userInitiated: true, openAtNs: 100_000_000)
        _ = sm10.handleAudioInterruptionBegan(nowNs: t)
        t += 100_000_000
        _ = sm10.handleAudioInterruptionEnded(nowNs: t)
        t += 100_000_000
        let arm10 = sm10.handlePiPSetPlaying(true, nowNs: t)
        XCTAssertNil(arm10.requestMuted)
        if let f = arm10.renderFrame { _ = sm10.handleFrameEnqueued(f, nowNs: t) }
        XCTAssertEqual(sm10.handlePiPSetPlaying(true, nowNs: t + 10_000_000_000).requestMuted, false)

        var sm10001 = FloatingControlStateMachine(isSupported: true)
        _ = sm10001.setEnabled(true, isSupported: true, nowNs: 0)
        applyAndCommit(&sm10001, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
        var t2 = openPiPAndSettle(&sm10001, userInitiated: true, openAtNs: 100_000_000)
        _ = sm10001.handleMediaServicesReset(nowNs: t2)
        t2 += 100_000_000
        let first = sm10001.handlePiPSetPlaying(true, nowNs: t2)
        XCTAssertNil(first.requestMuted)
        if let f = first.renderFrame { _ = sm10001.handleFrameEnqueued(f, nowNs: t2) }
        XCTAssertNil(sm10001.handlePiPSetPlaying(true, nowNs: t2 + 10_001_000_000).requestMuted)
        XCTAssertTrue(sm10001.isUnmuteArmed)
        XCTAssertEqual(sm10001.handlePiPSetPlaying(true, nowNs: t2 + 10_001_000_000 + 300_000_000).requestMuted, false)
    }

    func testAnyNewEventTakesArmingBackAndComposesWithPostOpenGuardInEveryOrder() {
        var sm = FloatingControlStateMachine(isSupported: true)
        _ = sm.setEnabled(true, isSupported: true, nowNs: 0)
        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
        var t = openPiPAndSettle(&sm, userInitiated: true, openAtNs: 100_000_000)

        _ = sm.handleAudioInterruptionBegan(nowNs: t)
        t += 100_000_000
        _ = sm.handleAudioInterruptionEnded(nowNs: t)
        t += 100_000_000
        let arm1 = sm.handlePiPSetPlaying(true, nowNs: t)
        XCTAssertTrue(sm.isUnmuteArmed)
        if let f = arm1.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: t) }

        t += 500_000_000
        let newInt = sm.handleAudioInterruptionBegan(nowNs: t)
        XCTAssertFalse(sm.isUnmuteArmed)
        XCTAssertTrue(newInt.cancelUnmuteArmTimeoutTimer)
        XCTAssertEqual(newInt.renderFrame?.showTapAgainToUnmute, false)
        if let f = newInt.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: t) }
        t += 200_000_000
        _ = sm.handleAudioInterruptionEnded(nowNs: t)
        t += 400_000_000
        let playAfterNewInt = sm.handlePiPSetPlaying(true, nowNs: t)
        XCTAssertNil(playAfterNewInt.requestMuted)
        XCTAssertTrue(sm.isUnmuteArmed)
        if let f = playAfterNewInt.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: t) }

        t += 400_000_000
        let reset = sm.handleMediaServicesReset(nowNs: t)
        XCTAssertFalse(sm.isUnmuteArmed)
        XCTAssertTrue(reset.cancelUnmuteArmTimeoutTimer)
        XCTAssertEqual(reset.renderFrame?.showTapAgainToUnmute, false)
        if let f = reset.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: t) }
        t += 400_000_000
        let armAfterReset = sm.handlePiPSetPlaying(true, nowNs: t)
        XCTAssertNil(armAfterReset.requestMuted)
        XCTAssertTrue(sm.isUnmuteArmed)
        if let f = armAfterReset.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: t) }

        t += 400_000_000
        let susp = sm.handlePiPSuspendedChanged(true, nowNs: t)
        XCTAssertFalse(sm.isUnmuteArmed)
        XCTAssertTrue(susp.cancelUnmuteArmTimeoutTimer)
        t += 400_000_000
        let unsusp = sm.handlePiPSuspendedChanged(false, nowNs: t)
        if let f = unsusp.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: t) }
        t += 400_000_000
        let armAfterSusp = sm.handlePiPSetPlaying(true, nowNs: t)
        XCTAssertNil(armAfterSusp.requestMuted)
        XCTAssertTrue(sm.isUnmuteArmed)
        if let f = armAfterSusp.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: t) }

        t += 400_000_000
        let pauseWhileArmed = sm.handlePiPSetPlaying(false, nowNs: t)
        XCTAssertEqual(pauseWhileArmed.requestMuted, true)
        XCTAssertFalse(sm.isUnmuteArmed)
        XCTAssertTrue(sm.requiresTwoTapUnmute)
        XCTAssertEqual(pauseWhileArmed.renderFrame?.showTapAgainToUnmute, false)

        // Order A: Interruption BEFORE open -> 1,500 ms post-open guard, then two-tap.
        var smOrderA = FloatingControlStateMachine(isSupported: true)
        _ = smOrderA.setEnabled(true, isSupported: true, nowNs: 0)
        applyAndCommit(&smOrderA, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
        _ = smOrderA.handleAudioInterruptionBegan(nowNs: 100_000_000)
        _ = smOrderA.handleAudioInterruptionEnded(nowNs: 200_000_000)
        smOrderA.noteUserInitiatedPiPStart(nowNs: 300_000_000)
        _ = smOrderA.handlePiPWillStart(nowNs: 310_000_000)
        _ = smOrderA.handlePiPDidStart(nowNs: 320_000_000)
        XCTAssertNil(smOrderA.handlePiPSetPlaying(true, nowNs: 1_819_000_000).requestMuted)
        XCTAssertFalse(smOrderA.isUnmuteArmed)
        XCTAssertNil(smOrderA.handlePiPSetPlaying(true, nowNs: 1_820_000_000).requestMuted)
        XCTAssertTrue(smOrderA.isUnmuteArmed)
        XCTAssertEqual(smOrderA.handlePiPSetPlaying(true, nowNs: 2_120_000_000).requestMuted, false)

        // Order B: Open, THEN interruption during 1,500 ms guard -> refused until 1,500 ms, then two-tap.
        var smOrderB = FloatingControlStateMachine(isSupported: true)
        _ = smOrderB.setEnabled(true, isSupported: true, nowNs: 0)
        applyAndCommit(&smOrderB, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
        _ = smOrderB.handlePiPWillStart(nowNs: 100_000_000)
        _ = smOrderB.handlePiPDidStart(nowNs: 120_000_000)
        _ = smOrderB.handleAudioInterruptionBegan(nowNs: 400_000_000)
        _ = smOrderB.handleAudioInterruptionEnded(nowNs: 600_000_000)
        XCTAssertNil(smOrderB.handlePiPSetPlaying(true, nowNs: 1_619_000_000).requestMuted)
        XCTAssertFalse(smOrderB.isUnmuteArmed)
        XCTAssertNil(smOrderB.handlePiPSetPlaying(true, nowNs: 1_620_000_000).requestMuted)
        XCTAssertTrue(smOrderB.isUnmuteArmed)
        XCTAssertEqual(smOrderB.handlePiPSetPlaying(true, nowNs: 1_920_000_000).requestMuted, false)
    }

    func testMuteAlwaysWorksAtOnceInEveryState() {
        var sm = FloatingControlStateMachine(isSupported: true)
        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: 10_000_000).requestMuted, true)

        _ = sm.setEnabled(true, isSupported: true, nowNs: 20_000_000)
        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: 30_000_000).requestMuted, true)

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .paused, muted: false, inputLevel: 0.0), nowNs: 40_000_000)
        _ = sm.handlePiPWillStart(nowNs: 50_000_000)
        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: 60_000_000).requestMuted, true)

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5), nowNs: 70_000_000)
        _ = sm.handlePiPDidStart(nowNs: 80_000_000)
        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: 100_000_000).requestMuted, true)

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 110_000_000)
        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: 120_000_000).requestMuted, true)

        _ = sm.handleAudioInterruptionBegan(nowNs: 200_000_000)
        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: 250_000_000).requestMuted, true)
        _ = sm.handleAudioInterruptionEnded(nowNs: 300_000_000)

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5), nowNs: 400_000_000)
        _ = sm.handlePiPSuspendedChanged(true, nowNs: 500_000_000)
        let pauseWhileSuspended = sm.handlePiPSetPlaying(false, nowNs: 510_000_000)
        XCTAssertEqual(pauseWhileSuspended.requestMuted, true)
        _ = sm.handlePiPSuspendedChanged(false, nowNs: 600_000_000)

        _ = sm.handleMediaServicesReset(nowNs: 700_000_000)
        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: 750_000_000).requestMuted, true)

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 800_000_000)
        let armed = sm.handlePiPSetPlaying(true, nowNs: 2_000_000_000)
        XCTAssertTrue(sm.isUnmuteArmed)
        if let f = armed.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: 2_000_000_000) }
        let muteWhileArmed = sm.handlePiPSetPlaying(false, nowNs: 2_050_000_000)
        XCTAssertEqual(muteWhileArmed.requestMuted, true)
        XCTAssertFalse(sm.isUnmuteArmed)
    }

    // MARK: - 3. Queued Suspension Observer Race & Closing Never Unmutes

    @MainActor
    func testQueuedSuspensionObserverCannotLoseRaceAgainstWillStopOrPlay() async {
        var clockNs: UInt64 = 1_000_000_000
        var liveSuspended = false
        var muteRequests: [Bool] = []
        var callbacks: [FloatingCallbackRecord] = []

        let controller = FloatingControlController(
            isSupported: true,
            nowNs: { clockNs },
            frameSink: StubVideoFrameSink(),
            liveSuspensionProviderForTesting: { liveSuspended }
        )
        controller.onRequestMuted = { requested in
            muteRequests.append(requested)
            controller.update(FloatingControlInput(captureState: .on, muted: requested, inputLevel: 0.5))
        }
        controller.onCallback = { callbacks.append($0) }

        controller.isEnabled = true
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5))

        controller.simulatePiPOpenForTesting(userInitiated: true)
        clockNs += 2_000_000_000

        controller.simulatePiPSetPlayingForTesting(false)
        XCTAssertEqual(muteRequests, [true])
        XCTAssertEqual(controller.displayState, .muted)

        liveSuspended = true
        let queuedObserverTask = Task { @MainActor in
            controller.handlePiPSuspendedChangedForTesting(true)
        }

        clockNs += 5_000_000
        controller.simulatePiPWillStopForTesting()
        XCTAssertEqual(muteRequests, [true])
        XCTAssertEqual(controller.displayState, .muted)
        let suspendedIdx = callbacks.firstIndex(where: { $0.kind == "suspended(true)" })
        let willStopIdx = callbacks.lastIndex(where: { $0.kind == "willStop" })
        XCTAssertNotNil(suspendedIdx)
        XCTAssertNotNil(willStopIdx)
        if let s = suspendedIdx, let w = willStopIdx {
            XCTAssertLessThan(s, w)
        }

        controller.simulatePiPDidStopForTesting()
        await queuedObserverTask.value
        XCTAssertEqual(muteRequests, [true])

        liveSuspended = false
        controller.update(FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0))
        controller.simulatePiPWillStartForTesting(userInitiated: false)
        controller.simulatePiPDidStartForTesting()
        clockNs += 2_000_000_000
        let requestsBeforeSuspendedPlay = muteRequests.count

        liveSuspended = true
        let queuedPlaySuspendTask = Task { @MainActor in
            controller.handlePiPSuspendedChangedForTesting(true)
        }
        controller.simulatePiPSetPlayingForTesting(true)
        XCTAssertEqual(muteRequests.count, requestsBeforeSuspendedPlay)
        XCTAssertFalse(controller.isUnmuteArmed)
        await queuedPlaySuspendTask.value

        liveSuspended = false
        let queuedUnsuspendTask = Task { @MainActor in
            controller.handlePiPSuspendedChangedForTesting(false)
        }
        clockNs += 100_000_000
        controller.simulatePiPSetPlayingForTesting(true)
        XCTAssertEqual(muteRequests.count, requestsBeforeSuspendedPlay)
        XCTAssertTrue(controller.isUnmuteArmed)
        await queuedUnsuspendTask.value
    }

    func testStateMachinePauseAlwaysMutesAndWillStopNeverUnmutesAtAnyDelay() {
        for delayNs: UInt64 in [0, 1_000_000, 4_000_000, 40_000_000, 100_000_000] {
            var sm = FloatingControlStateMachine(isSupported: true)
            _ = sm.setEnabled(true, isSupported: true, nowNs: 0)
            applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5), nowNs: 100_000_000)
            let t = openPiPAndSettle(&sm, userInitiated: true, openAtNs: 200_000_000)

            let pause = sm.handlePiPSetPlaying(false, nowNs: t)
            XCTAssertEqual(pause.requestMuted, true)
            XCTAssertEqual(pause.muteAction, .pause)
            applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: t + 500_000)

            let willStop = sm.handlePiPWillStop(nowNs: t + delayNs)
            XCTAssertNil(willStop.requestMuted, "willStop at +\(delayNs) ns must never unmute by itself")
            XCTAssertNil(willStop.muteAction, "willStop must never emit a mute action")
            let didStop = sm.handlePiPDidStop()
            XCTAssertNil(didStop.requestMuted)
            XCTAssertNil(didStop.muteAction)
        }
    }

    // MARK: - Asynchronous Decode Failures, Bounded Backoff & Stopping While Hidden

    @MainActor
    func testAsyncDecodeFailureClearsDisplayAndCachesUsesBoundedBackoffAndStopsWhenHidden() {
        let sink = StubVideoFrameSink()
        let realRenderer = FloatingControlFrameRenderer(maxOutstandingBuffers: 4)
        var clockNs: UInt64 = 1_000_000_000

        let controller = FloatingControlController(
            isSupported: true,
            nowNs: { clockNs },
            renderer: realRenderer,
            frameSink: sink
        )

        controller.isEnabled = true
        controller.update(FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0))
        XCTAssertEqual(controller.lastRenderedFrameSpec?.displayState, .muted)

        clockNs += 300_000_000
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.6))
        XCTAssertEqual(controller.lastRenderedFrameSpec?.displayState, .micOn)
        let enqueuedBeforeAsyncFailure = sink.enqueuedCount

        clockNs += 5_000_000
        NotificationCenter.default.post(
            name: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            object: controller.displayLayer.sampleBufferRenderer
        )

        XCTAssertEqual(sink.flushRemovingImageCount, 1)
        XCTAssertNil(controller.lastRenderedFrameSpec)
        XCTAssertNil(controller.stateMachineLastRenderedFrameForTesting)
        XCTAssertEqual(controller.stateMachinePendingFrameForTesting?.displayState, .micOn)
        XCTAssertEqual(sink.enqueuedCount, enqueuedBeforeAsyncFailure)
        XCTAssertTrue(controller.hasPendingFrameRetryTimerForTesting)
        XCTAssertEqual(controller.frameRetryAttemptForTesting, 1)

        let retryDelaysNs: [UInt64] = [50_000_000, 100_000_000, 250_000_000, 500_000_000, 1_000_000_000]
        for (idx, delayNs) in retryDelaysNs.enumerated() {
            clockNs += delayNs
            controller.triggerFrameRetryForTesting()
            XCTAssertEqual(sink.enqueuedCount, enqueuedBeforeAsyncFailure + idx + 1)
            clockNs += 5_000_000
            controller.simulateAsyncDecodeFailureForTesting()
            XCTAssertEqual(sink.flushRemovingImageCount, idx + 2)
            XCTAssertNil(controller.lastRenderedFrameSpec)
            XCTAssertEqual(
                controller.frameRetryAttemptForTesting,
                min(idx + 2, FloatingControlStateMachine.frameRetryBackoffScheduleNs.count)
            )
            XCTAssertTrue(controller.hasPendingFrameRetryTimerForTesting)
        }

        let enqueuedBeforeStateChange = sink.enqueuedCount
        clockNs += 100_000_000
        controller.update(FloatingControlInput(captureState: .paused, muted: false, inputLevel: 0.0))
        XCTAssertEqual(controller.stateMachinePendingFrameForTesting?.displayState, .paused)
        XCTAssertEqual(sink.enqueuedCount, enqueuedBeforeStateChange)

        clockNs += 100_000_000
        controller.setAppInBackground(true)
        XCTAssertFalse(controller.hasPendingFrameRetryTimerForTesting)

        let enqueuedWhileHidden = sink.enqueuedCount
        clockNs += 100_000_000
        controller.simulateAsyncDecodeFailureForTesting()
        XCTAssertFalse(controller.hasPendingFrameRetryTimerForTesting)
        XCTAssertEqual(sink.enqueuedCount, enqueuedWhileHidden)

        clockNs += 100_000_000
        controller.setAppInBackground(false)
        XCTAssertEqual(sink.enqueuedCount, enqueuedWhileHidden + 1)
        XCTAssertEqual(controller.lastRenderedFrameSpec?.displayState, .paused)

        clockNs += FloatingControlStateMachine.decodeFailureRecoveryWindowNs + 100_000_000
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.4))
        XCTAssertEqual(controller.lastRenderedFrameSpec?.displayState, .micOn)
        XCTAssertEqual(controller.frameRetryAttemptForTesting, 0)
    }

    func testStateMachineCommitsRenderedFrameOnlyAfterEnqueueAndRetriesWithBoundedBackoff() {
        var sm = FloatingControlStateMachine(isSupported: true)
        let enable = sm.setEnabled(true, isSupported: true, nowNs: 0)
        if let f = enable.renderFrame { _ = sm.handleFrameEnqueued(f, nowNs: 0) }

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 100_000_000)
        let unmuteEffects = sm.applyConfirmedInput(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5), nowNs: 200_000_000)
        let targetSpec = unmuteEffects.renderFrame
        XCTAssertEqual(targetSpec?.displayState, .micOn)
        XCTAssertEqual(sm.lastRenderedFrame?.displayState, .muted)

        let expectedDelays: [UInt64] = [50_000_000, 100_000_000, 250_000_000, 500_000_000, 1_000_000_000, 1_000_000_000]
        var now: UInt64 = 200_000_000
        for expectedDelay in expectedDelays {
            let fail = sm.handleFrameRenderFailed(targetSpec!, clearedDisplayedImage: true, nowNs: now)
            XCTAssertNil(sm.lastRenderedFrame)
            XCTAssertEqual(fail.scheduleFrameRetryDelayNs, expectedDelay)
            now += expectedDelay
            let retry = sm.handleFrameRetryDue(nowNs: now)
            XCTAssertEqual(retry.renderFrame?.displayState, .micOn)
        }

        let steady = sm.applyConfirmedInput(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5), nowNs: now + 50_000_000)
        _ = sm.handleFrameEnqueued(steady.renderFrame!, nowNs: now + 50_000_000)
        XCTAssertEqual(sm.lastRenderedFrame?.displayState, .micOn)
        XCTAssertNil(sm.pendingFrame)
        XCTAssertEqual(sm.frameRetryAttempt, 0)
    }

    @MainActor
    func testControllerClearsObsoleteImageOnFailureAndCoalescesWhileNotReady() {
        let sink = StubVideoFrameSink()
        let realRenderer = FloatingControlFrameRenderer(maxOutstandingBuffers: 4)
        var shouldFailAllocation = false
        var allocationCalls = 0
        var clockNs: UInt64 = 1_000_000_000

        let controller = FloatingControlController(
            isSupported: true,
            nowNs: { clockNs },
            renderer: realRenderer,
            frameSink: sink,
            sampleBufferFactory: { spec, pts in
                allocationCalls += 1
                if shouldFailAllocation { return nil }
                return realRenderer.makeSampleBuffer(for: spec, presentationTime: pts)
            }
        )

        controller.isEnabled = true
        controller.update(FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0))
        XCTAssertEqual(controller.lastRenderedFrameSpec?.displayState, .muted)

        shouldFailAllocation = true
        clockNs += 300_000_000
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.6))
        XCTAssertEqual(sink.flushRemovingImageCount, 1)
        XCTAssertNil(controller.lastRenderedFrameSpec)

        shouldFailAllocation = false
        clockNs += 60_000_000
        controller.triggerFrameRetryForTesting()
        XCTAssertEqual(controller.lastRenderedFrameSpec?.displayState, .micOn)

        sink.isReadyForMoreMediaData = false
        let allocBeforeStall = allocationCalls
        clockNs += 300_000_000
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.9))
        clockNs += 300_000_000
        controller.update(FloatingControlInput(captureState: .off, muted: false, inputLevel: 0.0))

        XCTAssertEqual(allocationCalls, allocBeforeStall)
        XCTAssertEqual(sink.flushRemovingImageCount, 2)
        XCTAssertGreaterThanOrEqual(sink.requestReadyCount, 1)
        XCTAssertNil(controller.lastRenderedFrameSpec)

        clockNs += 50_000_000
        sink.simulateBecomeReady()
        XCTAssertEqual(allocationCalls, allocBeforeStall + 1)
        XCTAssertEqual(controller.lastRenderedFrameSpec?.displayState, .off)
    }

    func testFrameRendererEnforcesPixelBufferPoolAllocationThresholdWithoutStandaloneFallback() throws {
        let renderer = FloatingControlFrameRenderer(maxOutstandingBuffers: 2)
        let spec = FloatingFrameSpec(displayState: .micOn, levelSegments: 6)

        var retained: [CMSampleBuffer] = []
        retained.append(try XCTUnwrap(renderer.makeSampleBuffer(for: spec, presentationTime: CMTime(value: 1, timescale: 5))))
        retained.append(try XCTUnwrap(renderer.makeSampleBuffer(for: spec, presentationTime: CMTime(value: 2, timescale: 5))))

        XCTAssertNil(renderer.makeSampleBuffer(for: spec, presentationTime: CMTime(value: 3, timescale: 5)))

        retained.removeAll()
        XCTAssertNotNil(renderer.makeSampleBuffer(for: spec, presentationTime: CMTime(value: 4, timescale: 5)))
    }

    // MARK: - 5. & Float4 Correction 3: Rendered-Target Mute Button (Press & Press-Less)

    @MainActor
    func testMuteButtonUsesRenderedTargetForPressAndPressLessActivation() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        h.composer.start()
        _ = await h.bringLinkToActiveAudioPath()
        XCTAssertFalse(h.composer.model.muted)

        let tracker = MuteButtonPressTracker()

        // 1. User begins pressing rendered "Mute" (target = true); floating window mutes before release.
        let muteBeforePress = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        XCTAssertEqual(muteBeforePress.title, "Mute")
        XCTAssertEqual(muteBeforePress.targetMuted, true)
        muteBeforePress.handlePressChanged(true)
        XCTAssertEqual(tracker.capturedTargetForTesting, true)

        h.composer.floatingControl?.onRequestMuted?(true)
        await h.assertEventually { h.composer.model.muted && h.capture.muted }

        // Re-rendered as "Unmute" before release -> release still commits captured target (true)!
        let reRendered = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        XCTAssertEqual(reRendered.title, "Unmute")
        reRendered.activate()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Stale Mute button must never unmute")
        XCTAssertTrue(h.composer.model.muted)
        XCTAssertTrue(h.capture.muted)

        // 2. VoiceOver / keyboard activation WITHOUT a press: rendered "Mute", another control mutes first.
        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually { !h.composer.model.muted && !h.capture.muted }

        let renderedForVoiceOver = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        XCTAssertEqual(renderedForVoiceOver.title, "Mute")
        XCTAssertEqual(renderedForVoiceOver.targetMuted, true)

        h.composer.floatingControl?.onRequestMuted?(true)
        await h.assertEventually { h.composer.model.muted && h.capture.muted }

        renderedForVoiceOver.activate()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Press-less activation of rendered Mute must stay muted")
        XCTAssertTrue(h.capture.muted)

        // 3. Delayed press observation AFTER another control muting between render and press.
        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually { !h.composer.model.muted }
        let renderedBeforePress = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        h.composer.floatingControl?.onRequestMuted?(true)
        await h.assertEventually { h.composer.model.muted }

        renderedBeforePress.handlePressChanged(true)
        XCTAssertEqual(tracker.capturedTargetForTesting, true)
        let afterMute = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        afterMute.activate()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted)

        // 4. Symmetric press-less activation on rendered "Unmute" when another control unmutes first.
        let renderedUnmute = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        XCTAssertEqual(renderedUnmute.title, "Unmute")
        XCTAssertEqual(renderedUnmute.targetMuted, false)
        h.composer.floatingControl?.onRequestMuted?(false)
        await h.assertEventually { !h.composer.model.muted }
        renderedUnmute.activate()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(h.composer.runner.currentSnapshot().machine.state.muted)
    }

    /// Step 1a: The mute button captures `(captureEpoch, muteOrder, wasRunning, targetMuted)`
    /// together at press time and sends those exact values at release. A stale Unmute across
    /// Stop+Start, Start-while-stopped, or an intervening Mute is refused by the runner; a Mute
    /// press always acts even across Stop+Start.
    @MainActor
    func testStep1aMuteButtonCapturesPressContextAndRejectsStaleUnmuteWhileMuteAlwaysActs() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.start()
        _ = await h.bringLinkToActiveAudioPath()
        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted && h.capture.muted }

        let tracker = MuteButtonPressTracker()

        // 1. Hold Unmute while running (epoch1), Stop + Start with another finger (epoch2), then release -> REFUSED!
        let epoch1 = h.composer.model.captureEpoch
        let order1 = h.composer.model.muteOrder
        let pressUnmuteRunning = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        XCTAssertEqual(
            pressUnmuteRunning.renderedRequest,
            MuteButtonRequest(targetMuted: false, captureEpoch: epoch1, muteOrder: order1, wasRunning: true)
        )
        pressUnmuteRunning.handlePressChanged(true)
        XCTAssertEqual(tracker.capturedRequestForTesting, pressUnmuteRunning.renderedRequest)

        h.composer.stop()
        await h.assertEventually { !h.composer.model.wanted && h.composer.model.muted }
        h.composer.start()
        _ = await h.bringLinkToActiveAudioPath(linkIndex: 1)
        await h.assertEventually { h.composer.model.wanted && h.composer.model.captureEpoch > epoch1 && h.composer.model.muted }

        let reRenderedNewSession = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        reRenderedNewSession.activate()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(
            h.composer.runner.currentSnapshot().machine.state.muted,
            "Stale Unmute press held across Stop+Start must NOT unmute the newer session"
        )
        XCTAssertTrue(h.capture.muted)

        // 2. Hold Unmute while running, intervening Mute advances muteOrder in the SAME epoch -> REFUSED!
        let orderBeforeInterveningMute = h.composer.model.muteOrder
        let pressUnmuteSameEpoch = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        pressUnmuteSameEpoch.handlePressChanged(true)

        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muteOrder > orderBeforeInterveningMute && h.composer.model.muted }

        let reRenderedSameEpoch = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        reRenderedSameEpoch.activate()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(
            h.composer.runner.currentSnapshot().machine.state.muted,
            "Stale Unmute press held across an intervening Mute must be refused by muteOrder"
        )
        XCTAssertTrue(h.capture.muted)

        // 3. Hold Unmute while stopped, Start with another finger, then release -> REFUSED!
        h.composer.stop()
        await h.assertEventually { !h.composer.model.wanted && h.composer.model.muted }
        let pressUnmuteStopped = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        XCTAssertEqual(pressUnmuteStopped.renderedRequest.wasRunning, false)
        pressUnmuteStopped.handlePressChanged(true)

        h.composer.start()
        _ = await h.bringLinkToActiveAudioPath(linkIndex: 2)
        await h.assertEventually { h.composer.model.wanted && h.composer.model.muted }

        let reRenderedAfterStart = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        reRenderedAfterStart.activate()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(
            h.composer.runner.currentSnapshot().machine.state.muted,
            "Stale stopped Unmute press held across Start must NOT unmute the started session"
        )
        XCTAssertTrue(h.capture.muted)

        // 4. Fresh Unmute press+release with no intervening change succeeds.
        let freshUnmute = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        freshUnmute.handlePressChanged(true)
        freshUnmute.activate()
        await h.assertEventually { !h.composer.model.muted && !h.capture.muted }

        // 5. Hold Mute while running, Stop + Start (still unmuted), then release -> Mute ALWAYS acts!
        let pressMute = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        XCTAssertEqual(pressMute.renderedRequest.targetMuted, true)
        pressMute.handlePressChanged(true)

        h.composer.stop()
        await h.assertEventually { !h.composer.model.wanted && !h.composer.model.muted }
        h.composer.start()
        _ = await h.bringLinkToActiveAudioPath(linkIndex: 3)
        await h.assertEventually { h.composer.model.wanted && !h.composer.model.muted }

        let reRenderedForMute = LinkedSenderView.makeMuteButtonBinding(
            model: h.composer.model,
            tracker: tracker,
            onSetMute: h.composer.senderActions.onSetMute
        )
        reRenderedForMute.activate()
        await h.assertEventually { h.composer.model.muted && h.capture.muted }
    }

    // MARK: - 6. Float4 Correction 1 & Mute + Two-Tap Persistence Across Stop & Restart

    @MainActor
    func testCorrection1TwoTapRequirementPersistsAcrossRestartRestoredUnarmedAndClearedOnlyByAcceptedUnmute() async throws {
        let suiteName = "do.claude.skymic.correction1.\(UUID().uuidString)"
        let sharedPeer = PeerRecord(
            id: DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        // Process 1: Start, connect, mute, suffer interruption while muted, arm Play once before exit.
        let h1 = try ConnectedFloatingHarness(suiteName: suiteName, peer: sharedPeer)
        await h1.assertLoadedPeer()
        h1.composer.floatingControlEnabled = true
        let f1 = try XCTUnwrap(h1.composer.floatingControl)

        h1.composer.start()
        _ = await h1.bringLinkToActiveAudioPath()
        h1.composer.setMute(true, origin: .appButton)
        await h1.assertEventually { h1.composer.model.muted && f1.displayState == .muted }
        XCTAssertFalse(f1.requiresTwoTapUnmute)

        h1.clock.advanceMs(100)
        h1.composer.handleAudioInterruptionBegan()
        h1.clock.advanceMs(200)
        h1.composer.handleAudioInterruptionEnded()
        XCTAssertTrue(f1.requiresTwoTapUnmute)
        await h1.assertEventually {
            h1.muteStateStore.load() == PersistedMuteState(muted: true, requiresTwoTapUnmute: true)
        }

        // Arm once before process termination: restart MUST restore unarmed!
        f1.simulatePiPOpenForTesting(userInitiated: true)
        h1.clock.advanceMs(1_500)
        f1.triggerPostOpenGuardExpiredForTesting()
        f1.simulatePiPSetPlayingForTesting(true)
        XCTAssertTrue(f1.isUnmuteArmed)
        XCTAssertTrue(h1.composer.model.muted)
        h1.shutdown(clearSuite: false)

        // Process 2: Brand new composer / runner / MuteStateStore from the SAME storage!
        let h2 = try ConnectedFloatingHarness(suiteName: suiteName, peer: sharedPeer)
        defer { h2.shutdown(clearSuite: false) }
        await h2.assertLoadedPeer()

        // Mute restored in SenderMachine & capture BEFORE Start, while floating option is still off!
        XCTAssertTrue(h2.composer.model.muted, "Mute must be restored before Start")
        XCTAssertTrue(h2.composer.runner.currentSnapshot().machine.state.muted)
        XCTAssertTrue(h2.capture.muted)
        XCTAssertNil(h2.composer.floatingControl, "No PiP controller before option is turned on")

        // Turn floating option on before Start: two-tap requirement restored UNARMED before Start!
        h2.composer.floatingControlEnabled = true
        let f2 = try XCTUnwrap(h2.composer.floatingControl)
        XCTAssertTrue(f2.requiresTwoTapUnmute, "Two-tap requirement must be restored before Start")
        XCTAssertFalse(f2.isUnmuteArmed, "Two-tap requirement must be restored unarmed before Start")

        // Start, connect, open window, wait 1,500 ms.
        h2.composer.start()
        let link2 = try await h2.requireLink()
        XCTAssertEqual(h2.capture.mutedAtStart.first, true, "capture.muted must be true BEFORE capture.start")
        XCTAssertTrue(h2.composer.model.muted)
        XCTAssertEqual(f2.displayState, .muted)
        XCTAssertTrue(f2.requiresTwoTapUnmute)
        XCTAssertFalse(f2.isUnmuteArmed)

        f2.simulatePiPOpenForTesting(userInitiated: true)
        h2.clock.advanceMs(1_500)
        h2.sendFreshHealth(on: link2)
        await h2.assertEventually { h2.composer.model.isAudioPathActiveToMac }
        f2.triggerPostOpenGuardExpiredForTesting()
        XCTAssertEqual(f2.playEligibility, .needsTwoTapsToUnmute)

        // One Play: still muted and shows TAP AGAIN TO UNMUTE!
        f2.simulatePiPSetPlayingForTesting(true)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(h2.composer.model.muted, "First Play after restart must keep muted")
        XCTAssertTrue(h2.capture.muted)
        XCTAssertEqual(f2.displayState, .muted)
        XCTAssertTrue(f2.isUnmuteArmed)
        XCTAssertEqual(f2.lastRenderedFrameSpec?.showTapAgainToUnmute, true)
        XCTAssertEqual(f2.lastRenderedFrameSpec?.subtitle, "TAP AGAIN TO UNMUTE")
        XCTAssertTrue(h2.muteStateStore.load().requiresTwoTapUnmute)

        // Second Play (+400 ms): accepted deliberate unmute clears the requirement!
        h2.clock.advanceMs(400)
        h2.sendFreshHealth(on: link2)
        f2.simulatePiPSetPlayingForTesting(true)
        await h2.assertEventually {
            !h2.composer.model.muted
                && !h2.capture.muted
                && f2.displayState == .micOn
                && !f2.requiresTwoTapUnmute
        }
        XCTAssertFalse(f2.isUnmuteArmed)
        XCTAssertEqual(h2.muteStateStore.load(), PersistedMuteState(muted: false, requiresTwoTapUnmute: false))

        // Process 3 from same storage sees cleared state.
        let h3 = try ConnectedFloatingHarness(suiteName: suiteName, peer: sharedPeer)
        defer { h3.shutdown(clearSuite: false) }
        XCTAssertFalse(h3.composer.model.muted)
        h3.composer.floatingControlEnabled = true
        XCTAssertEqual(h3.composer.floatingControl?.requiresTwoTapUnmute, false)
    }

    @MainActor
    func testMutePersistsAcrossStopAndAppRestartAndShowsMutedAfterStart() async throws {
        let suiteName = "do.claude.skymic.mute-persistence.\(UUID().uuidString)"
        let sharedPeer = PeerRecord(
            id: DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let h1 = try ConnectedFloatingHarness(suiteName: suiteName, peer: sharedPeer)
        await h1.assertLoadedPeer()
        h1.composer.floatingControlEnabled = true

        h1.composer.start()
        _ = await h1.bringLinkToActiveAudioPath()
        XCTAssertFalse(h1.composer.model.muted)

        h1.composer.setMute(true, origin: .appButton)
        await h1.assertEventually { h1.composer.model.muted && h1.muteStateStore.load().muted }

        h1.composer.stop()
        await h1.assertEventually { !h1.composer.model.wanted }
        XCTAssertTrue(h1.composer.model.muted, "Mute must survive Stop")
        XCTAssertTrue(h1.capture.muted)
        XCTAssertTrue(h1.muteStateStore.load().muted)
        XCTAssertTrue(h1.composer.model.primaryStatusSubtitle.localizedCaseInsensitiveContains("muted"))

        // Second start in same process: capture starts muted and user sees Muted!
        h1.composer.start()
        _ = await h1.bringLinkToActiveAudioPath(linkIndex: 1)
        XCTAssertEqual(h1.capture.mutedAtStart.last, true)
        XCTAssertTrue(h1.composer.model.muted)
        XCTAssertEqual(h1.composer.model.primaryStatusTitle, "Muted")
        XCTAssertEqual(h1.composer.floatingControl?.displayState, .muted)
        h1.shutdown(clearSuite: false)

        // Process restart from same storage.
        let h2 = try ConnectedFloatingHarness(suiteName: suiteName, peer: sharedPeer)
        defer { h2.shutdown(clearSuite: false) }
        await h2.assertLoadedPeer()
        XCTAssertTrue(h2.composer.model.muted)
        XCTAssertTrue(h2.capture.muted)

        h2.composer.floatingControlEnabled = true
        h2.composer.start()
        _ = await h2.bringLinkToActiveAudioPath()
        XCTAssertEqual(h2.capture.mutedAtStart.first, true)
        XCTAssertEqual(h2.composer.model.primaryStatusTitle, "Muted")
        XCTAssertEqual(h2.composer.floatingControl?.displayState, .muted)

        // Unmute, Stop, Restart -> starts unmuted!
        h2.composer.setMute(false, origin: .appButton)
        await h2.assertEventually { !h2.composer.model.muted && !h2.muteStateStore.load().muted }
        h2.composer.stop()
        await h2.assertEventually { !h2.composer.model.wanted }

        let h3 = try ConnectedFloatingHarness(suiteName: suiteName, peer: sharedPeer)
        defer { h3.shutdown(clearSuite: false) }
        await h3.assertLoadedPeer()
        XCTAssertFalse(h3.composer.model.muted)
        // Can mute while stopped before first Start.
        h3.composer.setMute(true, origin: .appButton)
        await h3.assertEventually { h3.composer.model.muted && h3.muteStateStore.load().muted }
        h3.composer.start()
        _ = await h3.bringLinkToActiveAudioPath()
        XCTAssertEqual(h3.capture.mutedAtStart.first, true)
        XCTAssertEqual(h3.composer.model.primaryStatusTitle, "Muted")
    }

    // MARK: - 7. Float4 Correction 2: Short Off-Main Suspension Begin+End Before MainActor

    @MainActor
    func testCorrection2ShortOffMainSuspensionBeginAndEndBeforeMainActorBlocksCloseRestoreAndRequiresTwoTapPlay() async {
        var clockNs: UInt64 = 1_000_000_000
        let liveSuspendedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        var muteRequests: [Bool] = []
        var callbacks: [FloatingCallbackRecord] = []

        let controller = FloatingControlController(
            isSupported: true,
            nowNs: { clockNs },
            frameSink: StubVideoFrameSink(),
            liveSuspensionProviderForTesting: { liveSuspendedLock.withLock { $0 } }
        )
        controller.onRequestMuted = { requested in
            muteRequests.append(requested)
            controller.update(FloatingControlInput(captureState: .on, muted: requested, inputLevel: 0.5))
        }
        controller.onCallback = { callbacks.append($0) }

        controller.isEnabled = true
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5))

        controller.simulatePiPOpenForTesting(userInitiated: true)
        clockNs += 2_000_000_000

        controller.simulatePiPSetPlayingForTesting(false)
        XCTAssertEqual(muteRequests, [true])

        let partADone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertFalse(Thread.isMainThread)
            liveSuspendedLock.withLock { $0 = true }
            controller.simulateSuspensionObserverCallbackForTesting(true)
            liveSuspendedLock.withLock { $0 = false }
            controller.simulateSuspensionObserverCallbackForTesting(false)
            partADone.signal()
        }
        XCTAssertEqual(partADone.wait(timeout: .now() + 15.0), .success)

        clockNs += 5_000_000
        controller.simulatePiPWillStopForTesting()
        XCTAssertEqual(muteRequests, [true])
        XCTAssertEqual(controller.displayState, .muted)
        XCTAssertTrue(controller.requiresTwoTapUnmute)
        let suspendedIdx = callbacks.firstIndex(where: { $0.kind == "suspended(true)" })
        let willStopIdx = callbacks.lastIndex(where: { $0.kind == "willStop" })
        if let s = suspendedIdx, let w = willStopIdx {
            XCTAssertLessThan(s, w)
        } else {
            XCTFail("Expected suspended(true) before willStop")
        }

        controller.simulatePiPDidStopForTesting()
        await Task.yield()
        XCTAssertEqual(muteRequests, [true])

        // Part B & C: short off-main suspension before Play, and another while armed.
        var clockB: UInt64 = 1_000_000_000
        let liveSuspendedB = OSAllocatedUnfairLock<Bool>(initialState: false)
        var muteRequestsB: [Bool] = []
        let sinkB = StubVideoFrameSink()
        let controllerB = FloatingControlController(
            isSupported: true,
            nowNs: { clockB },
            frameSink: sinkB,
            liveSuspensionProviderForTesting: { liveSuspendedB.withLock { $0 } }
        )
        controllerB.onRequestMuted = { requested in
            muteRequestsB.append(requested)
            controllerB.update(FloatingControlInput(captureState: .on, muted: requested, inputLevel: 0.5))
        }
        controllerB.isEnabled = true
        controllerB.update(FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0))

        controllerB.simulatePiPOpenForTesting(userInitiated: true)
        clockB += 2_000_000_000
        controllerB.triggerPostOpenGuardExpiredForTesting()
        XCTAssertFalse(controllerB.requiresTwoTapUnmute)

        let partBDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            liveSuspendedB.withLock { $0 = true }
            controllerB.simulateSuspensionObserverCallbackForTesting(true)
            liveSuspendedB.withLock { $0 = false }
            controllerB.simulateSuspensionObserverCallbackForTesting(false)
            partBDone.signal()
        }
        XCTAssertEqual(partBDone.wait(timeout: .now() + 15.0), .success)

        controllerB.simulatePiPSetPlayingForTesting(true)
        XCTAssertTrue(muteRequestsB.isEmpty)
        XCTAssertTrue(controllerB.requiresTwoTapUnmute)
        XCTAssertTrue(controllerB.isUnmuteArmed)
        XCTAssertEqual(controllerB.lastRenderedFrameSpec?.subtitle, "TAP AGAIN TO UNMUTE")

        clockB += 400_000_000
        let partCDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            liveSuspendedB.withLock { $0 = true }
            controllerB.simulateSuspensionObserverCallbackForTesting(true)
            liveSuspendedB.withLock { $0 = false }
            controllerB.simulateSuspensionObserverCallbackForTesting(false)
            partCDone.signal()
        }
        XCTAssertEqual(partCDone.wait(timeout: .now() + 15.0), .success)
        controllerB.simulatePiPSetPlayingForTesting(true)
        XCTAssertTrue(muteRequestsB.isEmpty)
        XCTAssertTrue(controllerB.isUnmuteArmed)

        clockB += 400_000_000
        controllerB.simulatePiPSetPlayingForTesting(true)
        XCTAssertEqual(muteRequestsB, [false])
        XCTAssertEqual(controllerB.displayState, .micOn)
        await Task.yield()
    }

    // MARK: - 8. Float4 Correction 4 & Footers (Closed vs Open, <= 12 Words/Sentence)

    @MainActor
    func testFooterSaysOpenWindowFirstWhenClosedAndNamesPlayOnlyWhenOpen() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        // Disabled -> no Play, <= 12 words, explains that closing mutes.
        XCTAssertTrue(h.composer.floatingControlFooterText.contains("Closing the window mutes the microphone."))
        XCTAssertTrue(FloatingControlSectionModel.disabled.footerText.contains("Closing the window mutes the microphone."))
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "disabled")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "disabled")

        // Unsupported -> no Play, <= 12 words.
        let hUnsupported = try ConnectedFloatingHarness(isSupported: false)
        defer { hUnsupported.shutdown() }
        hUnsupported.composer.floatingControlEnabled = true
        assertFooterDoesNotNamePlay(hUnsupported.composer.floatingControlFooterText, context: "unsupported")
        assertEverySentenceAtMost12Words(hUnsupported.composer.floatingControlFooterText, context: "unsupported")

        // Enabled, window closed (.ready) while stopped -> "Open the window first", no Play.
        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        XCTAssertEqual(floating.windowStatus, .ready)
        XCTAssertTrue(h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("open the window first"))
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "ready stopped")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "ready stopped")

        // Start, connect, mute, interrupt while window closed.
        h.composer.start()
        let link = try await h.requireLink()
        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted }
        h.composer.handleAudioInterruptionBegan()
        h.composer.handleAudioInterruptionEnded()

        // Starting (.starting) -> must not name Play.
        floating.simulatePiPWillStartForTesting(userInitiated: false)
        XCTAssertEqual(floating.windowStatus, .starting)
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "starting")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "starting")

        // Open (.open) inside 1,500 ms guard -> names Play truthfully (wait briefly before Play).
        floating.simulatePiPDidStartForTesting()
        XCTAssertEqual(floating.windowStatus, .open)
        XCTAssertEqual(floating.playEligibility, .refusedPostOpenGuard)
        XCTAssertTrue(h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("play"))
        XCTAssertFalse(h.composer.floatingControlFooterText.contains("Tap Play to unmute"))
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "open post-open guard")

        // Past 1,500 ms guard, two-tap required -> "Tap Play twice".
        await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link) }
        await h.assertEventually { h.composer.model.isAudioPathActiveToMac }
        floating.triggerPostOpenGuardExpiredForTesting()
        XCTAssertEqual(floating.playEligibility, .needsTwoTapsToUnmute)
        XCTAssertTrue(h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("play"))
        XCTAssertTrue(h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("twice"))
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "open needs two taps")

        // First Play arms -> "Tap Play again within 10 seconds".
        floating.simulatePiPSetPlayingForTesting(true)
        XCTAssertEqual(floating.playEligibility, .tapAgainToUnmute)
        XCTAssertTrue(h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("again"))
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "open armed")

        // Suspended -> must not name Play.
        floating.handlePiPSuspendedChangedForTesting(true)
        XCTAssertEqual(floating.windowStatus, .suspended)
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "suspended")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "suspended")
        floating.handlePiPSuspendedChangedForTesting(false)

        // Close window while muted with two-tap required -> MUST say "Open the window first" and NEVER name Play!
        floating.simulatePiPWillStopForTesting()
        floating.simulatePiPDidStopForTesting()
        XCTAssertEqual(floating.windowStatus, .ready)
        XCTAssertTrue(h.composer.model.muted)
        XCTAssertTrue(floating.requiresTwoTapUnmute)
        XCTAssertTrue(
            h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("open the window first"),
            "Got: \(h.composer.floatingControlFooterText)"
        )
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "ready muted after interruption")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "ready muted after interruption")

        // Closed while unmuted & while interrupted -> "Open the window first", no Play.
        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually { !h.composer.model.muted }
        XCTAssertTrue(h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("open the window first"))
        XCTAssertTrue(h.composer.floatingControlFooterText.contains("Closing the window mutes the microphone."))
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "ready unmuted")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "ready unmuted")

        // Open while unmuted past guard -> includes "Closing the window mutes the microphone.", <= 12 words.
        floating.simulatePiPOpenForTesting(userInitiated: true)
        await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link) }
        await h.assertEventually { h.composer.model.isAudioPathActiveToMac }
        floating.triggerPostOpenGuardExpiredForTesting()
        XCTAssertTrue(h.composer.floatingControlFooterText.contains("Closing the window mutes the microphone."))
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "open unmuted")
        floating.simulatePiPWillStopForTesting()
        floating.simulatePiPDidStopForTesting()

        h.capture.emitState(.interrupted("Call"))
        await h.assertEventually {
            if case .interrupted = h.composer.model.capture { return true }
            return false
        }
        XCTAssertTrue(h.composer.floatingControlFooterText.localizedCaseInsensitiveContains("open the window first"))
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "ready interrupted")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "ready interrupted")

        // Open while interrupted -> Play blocked, <= 12 words.
        floating.simulatePiPWillStartForTesting(userInitiated: false)
        floating.simulatePiPDidStartForTesting()
        XCTAssertFalse(h.composer.floatingControlFooterText.contains("Tap Play to unmute"))
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "open interrupted")

        // Failed -> no Play, <= 12 words.
        floating.simulatePiPFailedToStartForTesting(errorDescription: "test")
        assertFooterDoesNotNamePlay(h.composer.floatingControlFooterText, context: "failed")
        assertEverySentenceAtMost12Words(h.composer.floatingControlFooterText, context: "failed")
    }

    // MARK: - Unchanged Explicit Local Actions & Async Confirmation Race

    func testExplicitLocalActionsForwardedIncludingUnchangedValuesAndCloseNeverUnmutes() {
        var sm = FloatingControlStateMachine(isSupported: true)
        _ = sm.setEnabled(true, isSupported: true, nowNs: 0)
        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
        let t = openPiPAndSettle(&sm, userInitiated: true, openAtNs: 100_000_000)

        let alreadyMutedPause = sm.handlePiPSetPlaying(false, nowNs: t)
        XCTAssertEqual(alreadyMutedPause.requestMuted, true)
        XCTAssertNil(sm.handlePiPWillStop(nowNs: t + 4_000_000).requestMuted)
        _ = sm.handlePiPDidStop()

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.5), nowNs: t + 50_000_000)
        let t2 = openPiPAndSettle(&sm, userInitiated: true, openAtNs: t + 100_000_000)
        XCTAssertEqual(sm.handlePiPSetPlaying(true, nowNs: t2).requestMuted, false)

        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: t2 + 100_000_000).requestMuted, true)
        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: t2 + 101_000_000)
        XCTAssertNil(sm.handlePiPWillStop(nowNs: t2 + 105_000_000).requestMuted)
    }

    func testAsyncOwnerNeverLosesNewerMuteWhileUnmuteIsAwaitingConfirmation() {
        var sm = FloatingControlStateMachine(isSupported: true)
        _ = sm.setEnabled(true, isSupported: true, nowNs: 0)
        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.0), nowNs: 50_000_000)
        let t = openPiPAndSettle(&sm, userInitiated: true, openAtNs: 100_000_000)

        XCTAssertEqual(sm.handlePiPSetPlaying(true, nowNs: t).requestMuted, false)
        XCTAssertEqual(sm.pendingRequestedMuted, false)
        XCTAssertEqual(sm.displayState, .muted)

        XCTAssertEqual(sm.handlePiPSetPlaying(false, nowNs: t + 10_000_000).requestMuted, true)
        XCTAssertEqual(sm.pendingRequestedMuted, true)

        var senderMachine = SenderMachine()
        _ = senderMachine.step(.mute(true), nowMs: 100, newID: UUID.init)
        _ = senderMachine.step(.mute(false), nowMs: 200, newID: UUID.init)
        _ = senderMachine.step(.mute(true), nowMs: 210, newID: UUID.init)
        XCTAssertTrue(senderMachine.state.muted)

        applyAndCommit(&sm, input: FloatingControlInput(captureState: .on, muted: senderMachine.state.muted, inputLevel: 0.0), nowNs: t + 20_000_000)
        XCTAssertNil(sm.pendingRequestedMuted)
        XCTAssertEqual(sm.displayState, .muted)
    }

    // MARK: - 10. Waveform History, Frame Renderer, Playback Range & Delegate Contract

    func testWaveformHistoryMovesAtMostFiveTimesPerSecondAndStaysFlatWhenSilent() {
        var sm = FloatingControlStateMachine(isSupported: true)
        if let f = sm.setEnabled(true, isSupported: true, nowNs: 0).renderFrame {
            _ = sm.handleFrameEnqueued(f, nowNs: 0)
        }

        let silentEnter = applyAndCommit(
            &sm,
            input: FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.0),
            nowNs: 1_000_000_000
        )
        XCTAssertEqual(silentEnter.renderFrame?.displayState, .micOn)
        XCTAssertEqual(silentEnter.renderFrame?.isWaveformFlat, true)

        for step in 1...10 {
            let idle = sm.applyConfirmedInput(
                FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.0),
                nowNs: 1_000_000_000 + UInt64(step) * 250_000_000
            )
            XCTAssertNil(idle.renderFrame)
            XCTAssertNil(idle.scheduleLevelTimerDelayNs)
        }

        var renderedLevelTimesNs: [UInt64] = []
        var scheduledTimerDueNs: UInt64?
        let startNs: UInt64 = 2_000_000_000

        for step in 1...200 {
            let now = startNs + UInt64(step) * 10_000_000
            if let due = scheduledTimerDueNs, now >= due {
                scheduledTimerDueNs = nil
                let timerEffects = sm.handleLevelThrottleTimerFired(nowNs: now)
                if let f = timerEffects.renderFrame {
                    _ = sm.handleFrameEnqueued(f, nowNs: now)
                    renderedLevelTimesNs.append(now)
                }
                if let nextDelay = timerEffects.scheduleLevelTimerDelayNs {
                    scheduledTimerDueNs = now + nextDelay
                }
            }

            let oscillatingLevel = Double((step % 12) + 1) / 12.0
            let effects = sm.applyConfirmedInput(
                FloatingControlInput(captureState: .on, muted: false, inputLevel: oscillatingLevel),
                nowNs: now
            )
            if effects.cancelLevelTimer { scheduledTimerDueNs = nil }
            if let delay = effects.scheduleLevelTimerDelayNs { scheduledTimerDueNs = now + delay }
            if let f = effects.renderFrame {
                _ = sm.handleFrameEnqueued(f, nowNs: now)
                renderedLevelTimesNs.append(now)
            }
        }

        XCTAssertGreaterThanOrEqual(renderedLevelTimesNs.count, 8)
        XCTAssertLessThanOrEqual(renderedLevelTimesNs.count, 10)
        for idx in 1..<renderedLevelTimesNs.count {
            XCTAssertGreaterThanOrEqual(renderedLevelTimesNs[idx] - renderedLevelTimesNs[idx - 1], FloatingControlStateMachine.levelUpdateMinIntervalNs)
        }
    }

    func testFrameRendererProducesWideVideoOnlyIOSurfaceBuffersAndDistinctStates() throws {
        let renderer = FloatingControlFrameRenderer()
        XCTAssertEqual(FloatingControlFrameRenderer.frameWidth, 960)
        XCTAssertEqual(FloatingControlFrameRenderer.frameHeight, 320)
        XCTAssertEqual(FloatingControlFrameRenderer.aspectRatio, 3.0, accuracy: 0.001)

        let voiceHistory: [UInt8] = [0, 0, 1, 3, 5, 7, 10, 8, 6, 4, 2, 1, 3, 6, 9, 11, 8, 5, 4, 7, 10, 9, 6, 8]
        let specs: [FloatingFrameSpec] = [
            FloatingFrameSpec(displayState: .micOn, levelSegments: 8, waveformHistory: voiceHistory),
            FloatingFrameSpec(displayState: .muted, levelSegments: 0),
            FloatingFrameSpec(displayState: .muted, levelSegments: 0, showTapAgainToUnmute: true),
            FloatingFrameSpec(displayState: .paused, levelSegments: 0),
            FloatingFrameSpec(displayState: .off, levelSegments: 0),
        ]

        var signatures: [[UInt8]] = []
        for (index, spec) in specs.enumerated() {
            let sb = try XCTUnwrap(renderer.makeSampleBuffer(for: spec, presentationTime: CMTime(value: CMTimeValue(index), timescale: 5)))
            let fmt = try XCTUnwrap(CMSampleBufferGetFormatDescription(sb))
            XCTAssertEqual(CMFormatDescriptionGetMediaType(fmt), kCMMediaType_Video)
            let pb = try XCTUnwrap(CMSampleBufferGetImageBuffer(sb))
            XCTAssertEqual(CVPixelBufferGetWidth(pb), 960)
            XCTAssertEqual(CVPixelBufferGetHeight(pb), 320)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(pb))

            let image = try XCTUnwrap(renderer.makeImage(for: spec))
            let cg = try XCTUnwrap(image.cgImage)
            signatures.append(coarseGreyscaleIconSignature(cgImage: cg))

            let small = try XCTUnwrap(renderer.makeScaledImage(for: spec, width: 192, height: 64))
            XCTAssertEqual(small.cgImage?.width, 192)
            XCTAssertEqual(small.cgImage?.height, 64)
        }

        for i in 0..<signatures.count {
            for j in (i + 1)..<signatures.count {
                let diffCount = zip(signatures[i], signatures[j]).filter { abs(Int($0) - Int($1)) > 20 }.count
                XCTAssertGreaterThan(diffCount, 40)
            }
        }
    }

    private func coarseGreyscaleIconSignature(cgImage: CGImage) -> [UInt8] {
        let w = 48
        let h = 16
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .medium
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return pixels
    }

    @MainActor
    func testPlaybackRangeContainsCurrentTimeAndRenewsBeforeAndBeyond24Hours() {
        var mockPlaybackSeconds: Double = 0
        var clockNs: UInt64 = 1_000_000_000
        let controller = FloatingControlController(
            isSupported: true,
            nowNs: { clockNs },
            playbackTime: { CMTime(seconds: mockPlaybackSeconds, preferredTimescale: 600) },
            frameSink: StubVideoFrameSink()
        )
        var callbackKinds: [String] = []
        controller.onCallback = { callbackKinds.append($0.kind) }

        controller.isEnabled = true
        controller.simulatePiPOpenForTesting(userInitiated: false)

        let initialRange = controller.simulateTimeRangeForPlaybackForTesting()
        XCTAssertTrue(CMTIMERANGE_IS_VALID(initialRange))
        XCTAssertEqual(initialRange.duration.seconds, FloatingControlController.playbackRangeDurationSeconds, accuracy: 0.1)
        XCTAssertTrue(CMTimeRangeContainsTime(initialRange, time: controller.currentPlaybackTime))

        let invalidationsBeforeMidpoint = controller.playbackStateInvalidationCount
        mockPlaybackSeconds = 12 * 3_600
        controller.checkPlaybackRangeRenewal()
        XCTAssertEqual(controller.playbackStateInvalidationCount, invalidationsBeforeMidpoint)

        mockPlaybackSeconds = 23 * 3_600 + 1
        clockNs += 1_000_000_000
        controller.checkPlaybackRangeRenewal()
        XCTAssertEqual(controller.playbackStateInvalidationCount, invalidationsBeforeMidpoint + 1)
        XCTAssertTrue(callbackKinds.contains("rangeRenewed"))
    }

    @MainActor
    func testDelegateContractAndLocalAudioSessionConfigInvariance() throws {
        try XCTSkipUnless(
            AVPictureInPictureController.isPictureInPictureSupported(),
            "AVKit delegate contract requires a PiP-supported test destination"
        )

        let session = AVAudioSession.sharedInstance()
        let categoryBefore = session.category
        let modeBefore = session.mode
        let optionsBefore = session.categoryOptions

        var clockNs: UInt64 = 1_000_000_000
        let controller = FloatingControlController(isSupported: true, nowNs: { clockNs })
        var muteRequests: [Bool] = []
        controller.onRequestMuted = { muteRequests.append($0) }

        controller.isEnabled = true
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.6))
        XCTAssertFalse(controller.displayLayer.preventsDisplaySleepDuringVideoPlayback)
        XCTAssertNotNil(controller.displayLayer.controlTimebase)

        let pip = openPiPController(controller, userInitiated: true)
        XCTAssertFalse(controller.pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(pip))
        XCTAssertFalse(controller.pictureInPictureControllerIsPlaybackPaused(pip))

        var skipCompleted = false
        controller.pictureInPictureController(pip, skipByInterval: CMTime(seconds: 15, preferredTimescale: 1)) {
            skipCompleted = true
        }
        XCTAssertTrue(skipCompleted)

        var restored: Bool?
        controller.pictureInPictureController(pip) { restored = $0 }
        XCTAssertEqual(restored, true)

        clockNs += 100_000_000
        controller.pictureInPictureController(pip, setPlaying: false)
        XCTAssertEqual(muteRequests, [true])
        controller.update(FloatingControlInput(captureState: .on, muted: true, inputLevel: 0.6))

        clockNs += 1_000_000_000
        controller.pictureInPictureController(pip, setPlaying: true)
        XCTAssertEqual(muteRequests, [true])

        clockNs += 500_000_000
        controller.pictureInPictureController(pip, setPlaying: true)
        XCTAssertEqual(muteRequests, [true, false])
        controller.update(FloatingControlInput(captureState: .on, muted: false, inputLevel: 0.6))

        XCTAssertEqual(session.category, categoryBefore)
        XCTAssertEqual(session.mode, modeBefore)
        XCTAssertEqual(session.categoryOptions, optionsBefore)
    }

    @MainActor
    func testFloatingControlReportsUnsupportedCleanlyWhenSystemDoesNotSupportPiP() {
        let controller = FloatingControlController(isSupported: false)
        XCTAssertEqual(controller.windowStatus, .disabled)
        controller.isEnabled = true
        XCTAssertEqual(controller.windowStatus, .unsupported)
        XCTAssertFalse(controller.isPictureInPictureSupported)
        XCTAssertFalse(controller.isPictureInPicturePossible)
        XCTAssertEqual(controller.renderedFrameCount, 0)
    }

    @MainActor
    func testMuteDuringPendingForegroundStartupIsPreservedAndAppliedBeforeCaptureStart() async throws {
        var isActive = true
        let permGate = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        let h = try ConnectedFloatingHarness(
            isApplicationActive: { isActive },
            requestRecordPermission: {
                await withCheckedContinuation { cont in
                    permGate.withLock { $0 = cont }
                }
            },
            simulatorToneEnabled: false
        )
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)

        h.composer.start()
        // Wait for permission prompt to suspend while still active, then background BEFORE permission completes.
        await h.assertEventually { permGate.withLock { $0 != nil } }
        isActive = false
        h.composer.runner.sendSync(.foreground(false))
        let cont = permGate.withLock { c -> CheckedContinuation<Bool, Never>? in
            let existing = c
            c = nil
            return existing
        }
        cont?.resume(returning: true)

        await h.assertEventually {
            h.composer.model.connectionPhase == .waitingForActivation
                && floating.displayState == .paused
        }
        XCTAssertEqual(h.capture.startCount, 0)

        // Mute from floating window while pending foreground startup.
        floating.onRequestMuted?(true)
        await h.assertEventually { h.composer.model.muted && floating.isPlaybackPaused }

        // Return to foreground -> capture starts with muted == true already applied!
        isActive = true
        h.composer.runner.sendSync(.foreground(true))
        _ = await h.bringLinkToActiveAudioPath()
        XCTAssertEqual(h.capture.startCount, 1)
        XCTAssertEqual(h.capture.mutedAtStart.first, true)
        XCTAssertTrue(h.composer.model.muted)
        XCTAssertEqual(floating.displayState, .muted)
    }

    @MainActor
    func testClosingWindowWithXLeavesMicMutedAndOwnWindowEndsPreserveMuteWithoutPause() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        h.composer.start()
        let link = try await h.requireLink()
        XCTAssertEqual(floating.displayState, .micOn)

        // 1. Closing the floating window with X (AVKit Pause + 4 ms + willStop + didStop):
        //    leaves microphone muted, never unmutes by itself, never stops capture, app shows Muted.
        floating.simulatePiPOpenForTesting(userInitiated: true)
        h.clock.advanceMs(500)
        h.sendFreshHealth(on: link)
        await h.assertEventually { floating.displayState == .micOn }

        floating.simulatePiPSetPlayingForTesting(false)
        h.clock.advanceMs(4)
        floating.simulatePiPWillStopForTesting()
        floating.simulatePiPDidStopForTesting()
        await h.assertEventually {
            h.composer.model.muted
                && h.capture.muted
                && h.composer.model.primaryStatusTitle == "Muted"
        }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Closing window with X must leave mic muted")
        XCTAssertTrue(h.capture.muted)
        XCTAssertEqual(h.capture.stopCount, 0)

        // 2. When our own code ends the window with no AVKit pause, mute state must not change!
        //    (a) App comes to the front (willEnterForeground + willStop + didStop, no setPlaying(false))
        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually { !h.composer.model.muted && !h.capture.muted }
        floating.simulatePiPOpenForTesting(userInitiated: true)
        h.composer.handleDidEnterBackground()
        h.composer.handleWillEnterForeground()
        floating.simulatePiPWillStopForTesting()
        floating.simulatePiPDidStopForTesting()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(h.composer.runner.currentSnapshot().machine.state.muted, "Returning to foreground without pause must keep unmuted")
        XCTAssertFalse(h.capture.muted)

        //    (b) Option turned off while open and unmuted -> stays unmuted; while muted -> stays muted.
        floating.simulatePiPOpenForTesting(userInitiated: true)
        h.composer.floatingControlEnabled = false
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(h.composer.runner.currentSnapshot().machine.state.muted, "Option off without pause must keep unmuted")
        XCTAssertFalse(h.capture.muted)

        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted && h.capture.muted }
        h.composer.floatingControlEnabled = true
        let floating2 = try XCTUnwrap(h.composer.floatingControl)
        floating2.simulatePiPOpenForTesting(userInitiated: true)
        h.composer.floatingControlEnabled = false
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Option off without pause must keep muted")
        XCTAssertTrue(h.capture.muted)

        //    (c) Sending stopped while open and unmuted -> stays unmuted.
        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually { !h.composer.model.muted && !h.capture.muted }
        h.composer.floatingControlEnabled = true
        let floating3 = try XCTUnwrap(h.composer.floatingControl)
        floating3.simulatePiPOpenForTesting(userInitiated: true)
        h.composer.stop()
        await h.assertEventually { !h.composer.model.wanted && floating3.displayState == .off }
        floating3.simulatePiPWillStopForTesting()
        floating3.simulatePiPDidStopForTesting()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(h.composer.runner.currentSnapshot().machine.state.muted, "Stopping without pause must keep unmuted")
    }

    // MARK: - 11. NEW Connected-App Required Tests

    /// Rule: When the Floating Control option is OFF, no `AVPictureInPictureController` (or
    /// `FloatingControlController`) object exists and microphone/audio-session/connection behave
    /// exactly as before. Fails if a PiP object is eagerly created while the option is off.
    @MainActor
    func testOptionOffCreatesNoPictureInPictureObjectAndBehavesIdentically() async throws {
        let session = AVAudioSession.sharedInstance()
        let categoryBefore = session.category
        let modeBefore = session.mode
        let optionsBefore = session.categoryOptions

        let h = try ConnectedFloatingHarness(enableSimulatedMacReceiver: true)
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        // Default is OFF: zero FloatingControlController and zero AVPictureInPictureController created!
        XCTAssertFalse(h.composer.floatingControlEnabled)
        XCTAssertNil(h.composer.floatingControl, "No FloatingControlController may exist while option is off")
        XCTAssertNil(h.composer.floatingHostViewBuilder, "No floating host view may be built while option is off")
        XCTAssertEqual(h.floatingFactoryCallCount, 0, "FloatingControl factory must not be called while option is off")
        XCTAssertEqual(h.composer.effectiveModel.floatingControl, .disabled)

        // Full connected session lifecycle while option is OFF: start -> send -> mute -> unmute -> stop.
        h.composer.start()
        _ = await h.bringLinkToActiveAudioPath()
        await h.assertEventually { h.composer.model.isSending }
        XCTAssertEqual(h.floatingFactoryCallCount, 0)
        XCTAssertNil(h.composer.floatingControl)

        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually {
            h.composer.model.muted && h.capture.muted && h.simulatedMacActiveMuted == true
        }
        XCTAssertEqual(h.floatingFactoryCallCount, 0)
        XCTAssertNil(h.composer.floatingControl)

        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually {
            !h.composer.model.muted && !h.capture.muted && h.simulatedMacActiveMuted == false
        }
        XCTAssertEqual(h.floatingFactoryCallCount, 0)
        XCTAssertNil(h.composer.floatingControl)

        h.composer.stop()
        await h.assertEventually { !h.composer.model.wanted }
        XCTAssertEqual(h.floatingFactoryCallCount, 0)
        XCTAssertNil(h.composer.floatingControl)

        // Attach the host view to a visible test window, force non-zero layout,
        // verify that the real AVKit AVPictureInPictureController and observations + timers are
        // actually created, then disable the option and verify BOTH controller references are
        // released and all timers/observations have stopped.
        let standaloneDisabled = FloatingControlController(isSupported: true, nowNs: { h.clock.nowNs() })
        XCTAssertFalse(hasInternalPiPControllerObject(standaloneDisabled), "Disabled controller must hold no AVPictureInPictureController")

        try XCTSkipUnless(
            AVPictureInPictureController.isPictureInPictureSupported(),
            "Real AVKit controller creation/teardown requires a PiP-supported test destination"
        )
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "No active UIWindowScene in simulator host"
        )
        let window = try XCTUnwrap(
            scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
            "No visible UIWindow in simulator host"
        )
        window.makeKeyAndVisible()

        weak var weakController: FloatingControlController?
        weak var weakAVKitController: AVPictureInPictureController?
        do {
            h.composer.floatingControlEnabled = true
            let createdController = try XCTUnwrap(h.composer.floatingControl)
            weakController = createdController
            XCTAssertEqual(h.floatingFactoryCallCount, 1)

            // Attach hostView to visible window with non-zero frame and force layout so production
            // creates the real AVPictureInPictureController.
            let hostView = createdController.hostView
            hostView.frame = CGRect(x: 0, y: 0, width: 120, height: 40)
            window.addSubview(hostView)
            hostView.setNeedsLayout()
            hostView.layoutIfNeeded()
            window.layoutIfNeeded()

            await h.assertEventually("AVPictureInPictureController must be created after window attach & non-zero layout") {
                createdController.pipControllerForTesting != nil
            }
            let avkitPiP = try XCTUnwrap(createdController.pipControllerForTesting)
            weakAVKitController = avkitPiP
            XCTAssertTrue(hasInternalPiPControllerObject(createdController))
            XCTAssertTrue(createdController.hasAnyActiveKVOObservationForTesting)

            // Simulate PiP open so post-open guard & playback-range renewal timers are running before teardown.
            createdController.simulatePiPOpenForTesting(userInitiated: true)
            XCTAssertTrue(createdController.hasAnyActiveTimerForTesting, "Expected active timers before teardown")

            // Turn the option OFF and detach hostView (matching SwiftUI view removal).
            // Timers stop immediately while Pause remains connected until AVKit reports stop;
            // once AVKit reports didStop, KVO observations, pipController, and controller release cleanly.
            h.composer.floatingControlEnabled = false
            hostView.removeFromSuperview()
            XCTAssertFalse(createdController.hasAnyActiveTimerForTesting, "All timers must stop on option-off teardown")
            XCTAssertTrue(createdController.isAwaitingStopTeardown, "Open window must await AVKit stop before detaching Pause")

            createdController.simulatePiPDidStopForTesting()
            XCTAssertFalse(createdController.isAwaitingStopTeardown)
            XCTAssertFalse(createdController.hasAnyActiveKVOObservationForTesting, "All KVO observations must invalidate once AVKit reports stop")
            XCTAssertNil(createdController.pipControllerForTesting, "Internal pipController reference must be cleared once AVKit reports stop")
        }
        // Wait for autoreleased UIKit/AVKit references to release across runloop turns.
        await Task.yield()
        _ = await h.waitUntilMain(timeoutSeconds: 15.0) {
            weakController == nil && weakAVKitController == nil
        }
        XCTAssertNil(h.composer.floatingControl, "Disabling option must release FloatingControlController")
        XCTAssertNil(weakController, "FloatingControlController must deallocate when AVKit reports stop")
        XCTAssertNil(weakAVKitController, "Created AVPictureInPictureController must deallocate when AVKit reports stop")

        XCTAssertEqual(session.category, categoryBefore)
        XCTAssertEqual(session.mode, modeBefore)
        XCTAssertEqual(session.categoryOptions, optionsBefore)
    }

    /// Step 1b: When the Floating Control option is switched off while the window is open,
    /// the Pause callback stays connected until AVKit reports stop, Play is refused immediately
    /// from the start of disable, and mute stays unchanged if AVKit sends no Pause.
    @MainActor
    func testStep1bOptionOffWhileOpenKeepsPauseConnectedUntilAVKitStopAndRefusesPlayImmediately() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.start()
        let link = try await h.requireLink()
        h.clock.advanceMs(200)
        h.sendFreshHealth(on: link)
        await h.assertEventually { h.composer.model.isSending }

        // 1. Unmuted + window open -> option switched OFF -> AVKit delivers Pause before didStop -> MUST MUTE!
        //    Play before didStop MUST be refused; after didStop the retiring controller detaches & deallocates.
        weak var weakRetiring1: FloatingControlController?
        do {
            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            weakRetiring1 = floating
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link) }
            await h.assertEventually { floating.displayState == .micOn }
            floating.triggerPostOpenGuardExpiredForTesting()

            h.composer.floatingControlEnabled = false
            XCTAssertNil(h.composer.floatingControl)
            XCTAssertTrue(floating.isAwaitingStopTeardown)

            // AVKit sends Pause while stopping -> reaches runner and mutes!
            floating.simulatePiPSetPlayingForTesting(false)
            await h.assertEventually { h.composer.model.muted && h.capture.muted }

            // AVKit sends Play before didStop -> REFUSED from the start of disable!
            floating.simulatePiPSetPlayingForTesting(true)
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Play during option-off teardown must be refused")
            XCTAssertTrue(h.capture.muted)

            // AVKit reports didStop -> teardown completes and callbacks detach.
            floating.simulatePiPWillStopForTesting()
            floating.simulatePiPDidStopForTesting()
            XCTAssertFalse(floating.isAwaitingStopTeardown)
            XCTAssertNil(floating.onMuteAction)
            XCTAssertNil(floating.onRequestMuted)
        }
        await Task.yield()
        _ = await h.waitUntilMain(timeoutSeconds: 15.0) { weakRetiring1 == nil }
        XCTAssertNil(weakRetiring1, "Retiring controller must deallocate once AVKit reports stop")

        // 2. Muted + window open (eligible for 1-tap Play) -> option switched OFF -> immediate Play is REFUSED!
        weak var weakRetiring2: FloatingControlController?
        do {
            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            weakRetiring2 = floating
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link) }
            await h.assertEventually { floating.displayState == .muted }
            floating.triggerPostOpenGuardExpiredForTesting()
            XCTAssertEqual(floating.playEligibility, .unmuteInOneTap)

            h.composer.floatingControlEnabled = false
            XCTAssertTrue(floating.isAwaitingStopTeardown)

            floating.simulatePiPSetPlayingForTesting(true)
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted, "Play must be refused immediately once option is turned off")
            XCTAssertTrue(h.capture.muted)

            floating.simulatePiPDidStopForTesting()
        }
        await Task.yield()
        _ = await h.waitUntilMain(timeoutSeconds: 15.0) { weakRetiring2 == nil }
        XCTAssertNil(weakRetiring2)

        // 3. Unmuted + window open -> option switched OFF -> NO Pause, only willStop + didStop -> stays unmuted!
        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually { !h.composer.model.muted && !h.capture.muted }

        weak var weakRetiring3: FloatingControlController?
        do {
            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            weakRetiring3 = floating
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link) }
            await h.assertEventually { floating.displayState == .micOn }

            h.composer.floatingControlEnabled = false
            floating.simulatePiPWillStopForTesting()
            floating.simulatePiPDidStopForTesting()
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertFalse(h.composer.runner.currentSnapshot().machine.state.muted, "Option off without AVKit Pause must keep mute unchanged")
            XCTAssertFalse(h.capture.muted)
        }
        await Task.yield()
        _ = await h.waitUntilMain(timeoutSeconds: 15.0) { weakRetiring3 == nil }
        XCTAssertNil(weakRetiring3)
    }

    /// Rule: The window shows the real state of the connected app: `MIC ON` ONLY while sound is
    /// really being sent to the Mac (`isSending == true`). Connecting, verifying, Mac output
    /// unavailable, stale audio (> 1.5 s), lost connection, reconnecting -> `PAUSED`.
    /// Connected & muted -> `MUTED`. Stopped -> `OFF`.
    @MainActor
    func testConnectedWindowShowsMicOnOnlyWhileSoundIsReallySentToMac() async throws {
        let h = try ConnectedFloatingHarness(autoEmitRunningOnStart: false)
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)

        // 1. Stopped -> OFF.
        XCTAssertEqual(floating.displayState, .off)
        XCTAssertEqual(floating.displayState.label, "OFF")

        // 2. Starting microphone -> PAUSED (never MIC ON!).
        h.composer.start()
        await h.assertEventually { h.composer.model.wanted && h.capture.startCount == 1 }
        XCTAssertEqual(floating.displayState, .paused)

        // 3. Mic running locally, but still connecting/verifying (Mac has NOT confirmed audio yet!) -> PAUSED!
        h.capture.emitState(.running)
        await h.assertEventually {
            h.composer.model.capture == .running && h.rtcFactory.createdLinks.count == 1
        }
        XCTAssertFalse(h.composer.model.isSending)
        XCTAssertEqual(floating.displayState, .paused, "Local mic running before Mac confirms audio must show PAUSED, never MIC ON")

        // 4. Connected & selected, but Mac audio device output is unavailable -> PAUSED!
        let link = try await h.requireLink(selected: true, outputAvailable: false)
        await h.assertEventually {
            h.composer.model.activeLink?.macOutputAvailable == false
        }
        XCTAssertFalse(h.composer.model.isSending)
        XCTAssertEqual(floating.displayState, .paused, "Mac output unavailable must show PAUSED, never MIC ON")

        // 5. Mac audio device output becomes available with fresh advancing audio -> MIC ON!
        h.clock.advanceMs(500)
        h.sendFreshHealth(on: link, selected: true, output: true)
        await h.assertEventually { h.composer.model.isSending && floating.displayState == .micOn }
        XCTAssertEqual(floating.displayState.label, "MIC ON")

        // 6. Audio report goes stale past 1,500 ms (before 3,000 ms watchdog!) -> PAUSED!
        h.clock.advanceMs(1_501)
        h.composer.runner.requestTelemetryRefreshAsync()
        await h.assertEventually { !h.composer.model.isSending && floating.displayState == .paused }
        XCTAssertEqual(floating.displayState.label, "PAUSED")

        // 7. Fresh audio arrives again -> MIC ON!
        h.clock.advanceMs(100)
        h.sendFreshHealth(on: link, selected: true, output: true)
        await h.assertEventually { h.composer.model.isSending && floating.displayState == .micOn }

        // 8. Muted on active link -> MUTED!
        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted && floating.displayState == .muted }
        XCTAssertEqual(floating.displayState.label, "MUTED")

        // 9. Stopped -> OFF!
        h.composer.stop()
        await h.assertEventually { !h.composer.model.wanted && floating.displayState == .off }
        XCTAssertEqual(floating.displayState.label, "OFF")
    }

    /// Required scenario: connection lost and back while the floating window is open.
    @MainActor
    func testConnectionLostAndBackWhileFloatingWindowIsOpen() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        let openGate = OSAllocatedUnfairLock<(block: Bool, waiters: [CheckedContinuation<Void, Never>])>(
            initialState: (false, [])
        )
        let boundary = h.boundary
        h.signaling.openHandler = { _, _ in
            let shouldWait = openGate.withLock { $0.block }
            if shouldWait {
                await withCheckedContinuation { cont in
                    let releaseNow = openGate.withLock { s -> Bool in
                        if !s.block { return true }
                        s.waiters.append(cont)
                        return false
                    }
                    if releaseNow { cont.resume() }
                }
            }
            return .success(FloatingLinkedSignalingChannelFake(boundary: boundary))
        }
        func releaseOpenGate() {
            let waiters = openGate.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.block = false
                let list = s.waiters
                s.waiters.removeAll()
                return list
            }
            for w in waiters { w.resume() }
        }

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        h.composer.start()
        let link1 = try await h.requireLink()

        floating.simulatePiPOpenForTesting(userInitiated: true)
        XCTAssertEqual(floating.windowStatus, .open)
        XCTAssertEqual(floating.displayState, .micOn)

        // Hold reconnect signaling open so we deterministically observe `.recovering` + `PAUSED`.
        openGate.withLock { $0.block = true }
        link1.emit(.closed(.unavailable))
        await h.assertEventually {
            !h.composer.model.isSending
                && h.composer.model.connectionPhase == .recovering
                && floating.displayState == .paused
        }
        XCTAssertEqual(floating.windowStatus, .open)
        XCTAssertEqual(floating.lastRenderedFrameSpec?.displayState, .paused)

        // Release reconnect signaling -> link 2 connects and window returns to MIC ON!
        h.clock.advanceMs(500)
        releaseOpenGate()
        let link2 = try await h.requireLink(linkIndex: 1)
        await h.assertEventually {
            h.composer.model.isSending && floating.displayState == .micOn
        }
        XCTAssertEqual(floating.windowStatus, .open)
        XCTAssertEqual(floating.lastRenderedFrameSpec?.displayState, .micOn)

        // Muted variant: mute -> drop connection -> PAUSED -> reconnect -> MUTED!
        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted && floating.displayState == .muted }

        openGate.withLock { $0.block = true }
        link2.emit(.closed(.unavailable))
        await h.assertEventually {
            h.composer.model.connectionPhase == .recovering && floating.displayState == .paused
        }
        // Play is blocked while disconnected/reconnecting!
        h.clock.advanceMs(2_000)
        floating.simulatePiPSetPlayingForTesting(true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(h.composer.model.muted, "Play while reconnecting must never unmute")

        releaseOpenGate()
        _ = try await h.requireLink(linkIndex: 2)
        await h.assertEventually {
            h.composer.model.isAudioPathActiveToMac
                && h.composer.model.muted
                && floating.displayState == .muted
        }
        XCTAssertEqual(floating.windowStatus, .open)
    }

    /// Required scenario: Mac removes the pairing while the floating window is open.
    @MainActor
    func testMacRemovesPairingWhileFloatingWindowIsOpen() async throws {
        let h = try ConnectedFloatingHarness(enableSimulatedMacReceiver: true)
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        h.composer.start()
        _ = try await h.requireLink()
        XCTAssertTrue(h.simulatedMacIsReceiving)

        floating.simulatePiPOpenForTesting(userInitiated: true)
        await h.advancePastPostOpenGuard { h.deliverSimulatedAudioPacketsToMac(count: 25) }
        await h.assertEventually { floating.displayState == .micOn }
        floating.triggerPostOpenGuardExpiredForTesting()

        // Mac revokes pairing -> ReceiverMachine sends bye("revoked") over simulated link!
        h.revokePairingOnSimulatedMac()

        await h.assertEventually {
            !h.composer.model.wanted
                && h.composer.model.haltReason == .pairingRevoked
                && floating.displayState == .off
        }
        XCTAssertEqual(floating.windowStatus, .open)
        XCTAssertEqual(floating.lastRenderedFrameSpec?.displayState, .off)
        XCTAssertEqual(floating.playEligibility, .refusedCaptureOff)
        XCTAssertGreaterThanOrEqual(h.capture.stopCount, 1)

        // Play is refused while halted/OFF; Pause still mutes in SenderMachine (rule c).
        floating.simulatePiPSetPlayingForTesting(true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(h.composer.model.wanted)
        XCTAssertEqual(floating.displayState, .off)

        floating.simulatePiPSetPlayingForTesting(false)
        await h.assertEventually {
            h.composer.model.muted && h.composer.runner.currentSnapshot().machine.state.muted
        }
    }

    /// Required scenario: mute (and unmute) in the floating window reaches the Mac over a simulated link,
    /// with `SenderEffectRunner` / `SenderMachine` as the sole mute owner.
    @MainActor
    func testMuteAndUnmuteInFloatingWindowReachMacOverSimulatedLink() async throws {
        let h = try ConnectedFloatingHarness(enableSimulatedMacReceiver: true)
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        h.composer.start()
        _ = try await h.requireLink()

        await h.assertEventually {
            h.composer.model.isSending
                && floating.displayState == .micOn
                && h.simulatedMacActiveMuted == false
        }

        floating.simulatePiPOpenForTesting(userInitiated: true)
        await h.advancePastPostOpenGuard { h.deliverSimulatedAudioPacketsToMac(count: 25) }
        await h.assertEventually { floating.displayState == .micOn }
        floating.triggerPostOpenGuardExpiredForTesting()

        // Pause in floating window -> SenderEffectRunner -> Capture + Control.state(muted: true) -> Mac ReceiverMachine!
        floating.simulatePiPSetPlayingForTesting(false)
        await h.assertEventually {
            h.composer.runner.currentSnapshot().machine.state.muted == true
                && h.capture.muted == true
                && h.simulatedMacActiveMuted == true
                && floating.displayState == .muted
        }

        // Play in floating window (> 40 ms after Pause, past 1,500 ms post-open guard) -> unmute reaches Mac!
        h.clock.advanceMs(200)
        h.deliverSimulatedAudioPacketsToMac(count: 25)
        floating.simulatePiPSetPlayingForTesting(true)
        await h.assertEventually {
            h.composer.runner.currentSnapshot().machine.state.muted == false
                && h.capture.muted == false
                && h.simulatedMacActiveMuted == false
                && floating.displayState == .micOn
        }
    }

    /// Required scenario: audio interruption during a reconnect requires two-tap confirmation after
    /// reconnect succeeds (never auto-unmuting on one Play).
    @MainActor
    func testInterruptionDuringReconnectRequiresTwoTapsAfterReconnectSucceeds() async throws {
        // Part A: Interruption during initial connect (before `.on` was ever reached) while muted.
        // Fails if interruption forwarding during connecting/reconnecting is removed!
        do {
            let h = try ConnectedFloatingHarness(enableSimulatedMacReceiver: true)
            defer { h.shutdown() }
            await h.assertLoadedPeer()

            h.composer.setMute(true, origin: .appButton)
            await h.assertEventually { h.composer.model.muted }
            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            floating.simulatePiPOpenForTesting(userInitiated: true)
            h.clock.advanceMs(1_600)
            floating.triggerPostOpenGuardExpiredForTesting()

            // Start -> connecting (PAUSED, never reached .on yet).
            h.composer.start()
            await h.assertEventually { h.composer.model.wanted && floating.displayState == .paused }
            XCTAssertFalse(floating.requiresTwoTapUnmute)

            // Audio interruption occurs during connecting/reconnecting!
            h.capture.emitState(.interrupted("Phone call"))
            await h.assertEventually {
                if case .interrupted = h.composer.model.capture { return true }
                return false
            }
            XCTAssertTrue(floating.isAudioInterrupted)
            XCTAssertTrue(floating.requiresTwoTapUnmute)

            // Interruption ends and connection completes -> MUTED, two-tap MUST be required!
            h.clock.advanceMs(300)
            h.capture.emitState(.running)
            _ = try await h.requireLink()
            await h.assertEventually {
                h.composer.model.isAudioPathActiveToMac
                    && h.composer.model.muted
                    && floating.displayState == .muted
                    && !floating.isAudioInterrupted
            }
            XCTAssertTrue(floating.requiresTwoTapUnmute)
            XCTAssertEqual(floating.playEligibility, .needsTwoTapsToUnmute)

            // First Play -> still muted, armed with TAP AGAIN TO UNMUTE!
            floating.simulatePiPSetPlayingForTesting(true)
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(h.composer.model.muted)
            XCTAssertTrue(floating.isUnmuteArmed)
            XCTAssertEqual(floating.lastRenderedFrameSpec?.subtitle, "TAP AGAIN TO UNMUTE")
            XCTAssertEqual(h.simulatedMacActiveMuted, true)

            // Second Play (+400 ms) -> unmutes and reaches Mac!
            h.clock.advanceMs(400)
            h.deliverSimulatedAudioPacketsToMac(count: 25)
            floating.simulatePiPSetPlayingForTesting(true)
            await h.assertEventually {
                !h.composer.model.muted
                    && h.simulatedMacActiveMuted == false
                    && floating.displayState == .micOn
            }
        }

        // Part B: Mid-session connection drop -> interruption during reconnect -> reconnect succeeds.
        do {
            let h = try ConnectedFloatingHarness()
            defer { h.shutdown() }
            await h.assertLoadedPeer()

            let openGate = OSAllocatedUnfairLock<(block: Bool, waiters: [CheckedContinuation<Void, Never>])>(
                initialState: (false, [])
            )
            let boundary = h.boundary
            h.signaling.openHandler = { _, _ in
                let shouldWait = openGate.withLock { $0.block }
                if shouldWait {
                    await withCheckedContinuation { cont in
                        let releaseNow = openGate.withLock { s -> Bool in
                            if !s.block { return true }
                            s.waiters.append(cont)
                            return false
                        }
                        if releaseNow { cont.resume() }
                    }
                }
                return .success(FloatingLinkedSignalingChannelFake(boundary: boundary))
            }
            func releaseOpenGate() {
                let waiters = openGate.withLock { s -> [CheckedContinuation<Void, Never>] in
                    s.block = false
                    let list = s.waiters
                    s.waiters.removeAll()
                    return list
                }
                for w in waiters { w.resume() }
            }

            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            h.composer.start()
            let link1 = try await h.requireLink()
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link1) }
            await h.assertEventually { floating.displayState == .micOn }
            floating.triggerPostOpenGuardExpiredForTesting()

            // Connection drops -> reconnecting (PAUSED) held open until interruption completes.
            openGate.withLock { $0.block = true }
            link1.emit(.closed(.unavailable))
            await h.assertEventually {
                h.composer.model.connectionPhase == .recovering && floating.displayState == .paused
            }

            // Interruption occurs during reconnect; Pause still works at once (rule c).
            h.capture.emitState(.interrupted("Siri"))
            await h.assertEventually { floating.isAudioInterrupted }
            floating.simulatePiPSetPlayingForTesting(false)
            await h.assertEventually { h.composer.model.muted && h.capture.muted }

            // Play during interruption+reconnect is refused and never arms.
            floating.simulatePiPSetPlayingForTesting(true)
            XCTAssertFalse(floating.isUnmuteArmed)

            // Interruption ends and link 2 reconnects -> MUTED, two-tap required!
            h.clock.advanceMs(400)
            h.capture.emitState(.running)
            releaseOpenGate()
            let link2 = try await h.requireLink(linkIndex: 1)
            await h.assertEventually {
                h.composer.model.isAudioPathActiveToMac
                    && h.composer.model.muted
                    && floating.displayState == .muted
                    && !floating.isAudioInterrupted
            }
            XCTAssertTrue(floating.requiresTwoTapUnmute)

            // Automatic / 1st Play only arms; 2nd Play (+400 ms) unmutes!
            floating.simulatePiPSetPlayingForTesting(true)
            XCTAssertTrue(floating.isUnmuteArmed)
            XCTAssertTrue(h.composer.model.muted)

            h.clock.advanceMs(400)
            h.sendFreshHealth(on: link2)
            floating.simulatePiPSetPlayingForTesting(true)
            await h.assertEventually {
                !h.composer.model.muted && floating.displayState == .micOn
            }
        }
    }

    /// Required scenario: Stop from the app while the floating window is open.
    @MainActor
    func testStopFromAppWhileFloatingWindowIsOpenPreservesMuteAndTwoTapRequirement() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        h.composer.start()
        let link1 = try await h.requireLink()

        floating.simulatePiPOpenForTesting(userInitiated: true)
        await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link1) }
        await h.assertEventually { floating.displayState == .micOn }
        floating.triggerPostOpenGuardExpiredForTesting()

        // Mute and trigger an interruption so requiresTwoTapUnmute == true.
        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted && floating.displayState == .muted }
        h.composer.handleAudioInterruptionBegan()
        h.composer.handleAudioInterruptionEnded()
        XCTAssertTrue(floating.requiresTwoTapUnmute)

        // Stop from the app while the floating window is open!
        h.composer.stop()
        await h.assertEventually {
            !h.composer.model.wanted && floating.displayState == .off
        }
        XCTAssertEqual(floating.windowStatus, .open, "Stopping capture keeps the open window alive showing OFF")
        XCTAssertEqual(floating.lastRenderedFrameSpec?.displayState, .off)
        XCTAssertTrue(h.composer.model.muted, "Mute must survive Stop")
        XCTAssertTrue(floating.requiresTwoTapUnmute, "Two-tap requirement must survive Stop")
        XCTAssertEqual(h.muteStateStore.load(), PersistedMuteState(muted: true, requiresTwoTapUnmute: true))

        // Play while stopped is refused.
        floating.simulatePiPSetPlayingForTesting(true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(h.composer.model.wanted)
        XCTAssertTrue(h.composer.model.muted)

        // Start again while window is still open -> starts muted, reconnects to MUTED, needs two taps!
        h.composer.start()
        let link2 = try await h.requireLink(linkIndex: 1)
        XCTAssertEqual(h.capture.mutedAtStart.last, true)
        await h.assertEventually { floating.displayState == .muted }
        XCTAssertTrue(floating.requiresTwoTapUnmute)

        floating.simulatePiPSetPlayingForTesting(true)
        XCTAssertTrue(floating.isUnmuteArmed)
        XCTAssertTrue(h.composer.model.muted)

        h.clock.advanceMs(400)
        h.sendFreshHealth(on: link2)
        floating.simulatePiPSetPlayingForTesting(true)
        await h.assertEventually { !h.composer.model.muted && floating.displayState == .micOn }
    }

    /// Required scenario: media services reset (`needsUserStart`) halts connected sender to OFF,
    /// preserves mute and two-tap requirement across restart, and requires two taps to unmute.
    @MainActor
    func testConnectedMediaResetHaltsToOffAndRequiresTwoTapsAfterRestart() async throws {
        let h = try ConnectedFloatingHarness()
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        h.composer.start()
        let link1 = try await h.requireLink()

        floating.simulatePiPOpenForTesting(userInitiated: true)
        await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link1) }
        await h.assertEventually { floating.displayState == .micOn }
        floating.triggerPostOpenGuardExpiredForTesting()

        // Mute cleanly, then suffer media services reset (`.needsUserStart`).
        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted && floating.displayState == .muted }

        h.capture.emitState(.needsUserStart)
        await h.assertEventually {
            !h.composer.model.wanted
                && h.composer.model.haltReason == .audioServicesReset
                && floating.displayState == .off
        }
        XCTAssertTrue(h.composer.model.muted)
        XCTAssertTrue(floating.requiresTwoTapUnmute)
        XCTAssertEqual(h.muteStateStore.load(), PersistedMuteState(muted: true, requiresTwoTapUnmute: true))

        // Play while halted is refused.
        floating.simulatePiPSetPlayingForTesting(true)
        XCTAssertFalse(h.composer.model.wanted)

        // Restart -> starts muted, connects -> MUTED, 1st Play arms TAP AGAIN TO UNMUTE, 2nd Play unmutes!
        h.composer.start()
        let link2 = try await h.requireLink(linkIndex: 1)
        XCTAssertEqual(h.capture.mutedAtStart.last, true)
        await h.assertEventually { floating.displayState == .muted }
        XCTAssertTrue(floating.requiresTwoTapUnmute)

        floating.simulatePiPSetPlayingForTesting(true)
        XCTAssertTrue(floating.isUnmuteArmed)
        XCTAssertTrue(h.composer.model.muted)

        h.clock.advanceMs(400)
        h.sendFreshHealth(on: link2)
        floating.simulatePiPSetPlayingForTesting(true)
        await h.assertEventually { !h.composer.model.muted && floating.displayState == .micOn }
    }

    // MARK: - 12. Visual Verification: iPad & iPhone Screens with Floating Control Off and On

    @MainActor
    func testRenderIPadAndIPhoneScreensWithFloatingOptionOffAndOn() throws {
        let outputDir: URL
        let keepOutput: Bool
        if let configured = ProcessInfo.processInfo.environment["NEXT1_SHOTS_DIR"], !configured.isEmpty {
            outputDir = URL(fileURLWithPath: configured, isDirectory: true)
            keepOutput = true
        } else {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skymic-floating-shots-\(UUID().uuidString)", isDirectory: true)
            keepOutput = false
        }
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            if !keepOutput {
                try? FileManager.default.removeItem(at: outputDir)
            }
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "No active UIWindowScene in simulator host"
        )
        let window = try XCTUnwrap(
            scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
            "No UIWindow in simulator host"
        )
        let container = UIViewController()
        container.view.backgroundColor = .systemBackground
        window.rootViewController = container
        window.makeKeyAndVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let renderer = FloatingControlFrameRenderer()
        let voiceHistory: [UInt8] = [1, 2, 4, 6, 8, 7, 5, 3, 2, 4, 7, 9, 10, 8, 6, 4, 5, 7, 9, 8, 6, 7, 8, 7]
        let micOnPreview = try XCTUnwrap(
            renderer.makeImage(for: FloatingFrameSpec(displayState: .micOn, levelSegments: 8, waveformHistory: voiceHistory))
        )
        let mutedTapAgainPreview = try XCTUnwrap(
            renderer.makeImage(for: FloatingFrameSpec(displayState: .muted, levelSegments: 0, showTapAgainToUnmute: true))
        )

        let baseSending = SenderStateCatalog.connectedSending
        let sendingFloatingOff = baseSending.withFloatingControl(.disabled)
        let sendingFloatingOn = baseSending.withFloatingControl(
            FloatingControlSectionModel(
                isEnabled: true,
                isSupported: true,
                isPictureInPicturePossible: true,
                isWindowOpen: false,
                statusText: "Ready",
                statusTone: .neutral,
                footerText: iPadAppComposer.floatingControlFooterText(
                    isEnabled: true,
                    windowStatus: .ready,
                    playEligibility: .refusedWindowClosed,
                    requiresTwoTapUnmute: false,
                    isAudioInterrupted: false,
                    model: baseSending
                )
            )
        )
        let mutedOpenTapAgainModel = SenderStateCatalog.connectedMuted.withFloatingControl(
            FloatingControlSectionModel(
                isEnabled: true,
                isSupported: true,
                isPictureInPicturePossible: true,
                isWindowOpen: true,
                statusText: "Open",
                statusTone: .open,
                footerText: iPadAppComposer.floatingControlFooterText(
                    isEnabled: true,
                    windowStatus: .open,
                    playEligibility: .tapAgainToUnmute,
                    requiresTwoTapUnmute: true,
                    isAudioInterrupted: false,
                    model: SenderStateCatalog.connectedMuted
                )
            )
        )

        let micOnDock: () -> AnyView = {
            AnyView(
                Image(uiImage: micOnPreview)
                    .resizable()
                    .scaledToFill()
            )
        }
        let mutedTapAgainDock: () -> AnyView = {
            AnyView(
                Image(uiImage: mutedTapAgainPreview)
                    .resizable()
                    .scaledToFill()
            )
        }

        struct ShotSpec {
            let filename: String
            let view: AnyView
            let size: CGSize
            let horizontal: UIUserInterfaceSizeClass
            let vertical: UIUserInterfaceSizeClass
        }

        let shots: [ShotSpec] = [
            ShotSpec(
                filename: "01-ipad-floating-off.png",
                view: AnyView(LinkedSenderView(model: sendingFloatingOff)),
                size: CGSize(width: 834, height: 1194),
                horizontal: .regular,
                vertical: .regular
            ),
            ShotSpec(
                filename: "02-ipad-floating-on.png",
                view: AnyView(LinkedSenderView(model: sendingFloatingOn, floatingHostView: micOnDock)),
                size: CGSize(width: 834, height: 1194),
                horizontal: .regular,
                vertical: .regular
            ),
            ShotSpec(
                filename: "03-iphone-floating-off.png",
                view: AnyView(LinkedSenderView(model: sendingFloatingOff)),
                size: CGSize(width: 393, height: 852),
                horizontal: .compact,
                vertical: .regular
            ),
            ShotSpec(
                filename: "04-iphone-floating-on.png",
                view: AnyView(LinkedSenderView(model: sendingFloatingOn, floatingHostView: micOnDock)),
                size: CGSize(width: 393, height: 852),
                horizontal: .compact,
                vertical: .regular
            ),
            ShotSpec(
                filename: "05-ipad-floating-on-open-tap-again.png",
                view: AnyView(LinkedSenderView(model: mutedOpenTapAgainModel, floatingHostView: mutedTapAgainDock)),
                size: CGSize(width: 834, height: 1194),
                horizontal: .regular,
                vertical: .regular
            ),
            ShotSpec(
                filename: "06-iphone-floating-on-open-tap-again.png",
                view: AnyView(LinkedSenderView(model: mutedOpenTapAgainModel, floatingHostView: mutedTapAgainDock)),
                size: CGSize(width: 393, height: 852),
                horizontal: .compact,
                vertical: .regular
            ),
        ]

        for shot in shots {
            let hosting = UIHostingController(rootView: shot.view)
            hosting.overrideUserInterfaceStyle = .light
            hosting.traitOverrides.horizontalSizeClass = shot.horizontal
            hosting.traitOverrides.verticalSizeClass = shot.vertical
            hosting.traitOverrides.userInterfaceStyle = .light

            container.addChild(hosting)
            hosting.view.translatesAutoresizingMaskIntoConstraints = true
            hosting.view.autoresizingMask = []
            hosting.view.frame = CGRect(origin: .zero, size: shot.size)
            hosting.view.backgroundColor = .systemGroupedBackground
            container.view.addSubview(hosting.view)
            hosting.didMove(toParent: container)

            hosting.view.setNeedsLayout()
            hosting.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            hosting.view.layoutIfNeeded()

            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 2.0
            fmt.opaque = true
            let imgRenderer = UIGraphicsImageRenderer(size: shot.size, format: fmt)
            let renderDeadline = Date().addingTimeInterval(5.0)
            var image = imgRenderer.image { _ in
                hosting.view.drawHierarchy(in: CGRect(origin: .zero, size: shot.size), afterScreenUpdates: true)
            }
            var data = try XCTUnwrap(image.pngData())
            while data.count <= 5_000 && Date() < renderDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                hosting.view.layoutIfNeeded()
                image = imgRenderer.image { _ in
                    hosting.view.drawHierarchy(in: CGRect(origin: .zero, size: shot.size), afterScreenUpdates: true)
                }
                data = try XCTUnwrap(image.pngData())
            }

            hosting.willMove(toParent: nil)
            hosting.view.removeFromSuperview()
            hosting.removeFromParent()

            XCTAssertGreaterThan(data.count, 5_000, "Shot \(shot.filename) unexpectedly small")
            try data.write(to: outputDir.appendingPathComponent(shot.filename), options: .atomic)
        }
    }

    // MARK: - 13. Next1 Review Regression Tests

    /// App Mute followed by PiP Close (`setPlaying(false)` + <= 40 ms `willStop`)
    /// BEFORE the app Mute snapshot reaches the floating window MUST stay muted.
    /// Also verifies that an intervening App Mute between PiP Pause and `willStop` blocks Close restore.
    @MainActor
    func testAppMuteBeforeCloseWithDelayedSnapshotNeverUnmutes() async throws {
        final class SnapshotHoldGate: @unchecked Sendable {
            private let lock = NSLock()
            private var held = false
            private var buffered: [(SenderRunnerSnapshot, @Sendable (SenderRunnerSnapshot) -> Void)] = []

            func setHeld(_ value: Bool) {
                lock.withLock { held = value }
            }

            func intercept(_ next: @escaping @Sendable (SenderRunnerSnapshot) -> Void) -> @Sendable (SenderRunnerSnapshot) -> Void {
                { [weak self] snap in
                    guard let self else {
                        next(snap)
                        return
                    }
                    let shouldHold = self.lock.withLock { () -> Bool in
                        if self.held {
                            self.buffered.append((snap, next))
                            return true
                        }
                        return false
                    }
                    if !shouldHold {
                        next(snap)
                    }
                }
            }

            func releaseAll() {
                let items = lock.withLock { () -> [(SenderRunnerSnapshot, @Sendable (SenderRunnerSnapshot) -> Void)] in
                    held = false
                    let list = buffered
                    buffered.removeAll()
                    return list
                }
                for (snap, next) in items {
                    next(snap)
                }
            }
        }

        // Case A: App Mute -> delayed snapshot -> PiP Close (Pause + 4 ms + willStop) -> MUST stay muted!
        do {
            let gate = SnapshotHoldGate()
            let h = try ConnectedFloatingHarness(
                snapshotObserverInterceptor: { next in gate.intercept(next) }
            )
            defer { h.shutdown() }
            await h.assertLoadedPeer()

            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            h.composer.start()
            let link = try await h.requireLink()
            floating.simulatePiPOpenForTesting(userInitiated: true)
            h.clock.advanceMs(500)
            h.sendFreshHealth(on: link)
            await h.assertEventually { floating.displayState == .micOn && !h.composer.model.muted }

            // Hold all runner snapshots so FloatingControl still believes mic is unmuted (`MIC ON`).
            gate.setHeld(true)

            // 1. User taps Mute in the app.
            h.composer.setMute(true, origin: .appButton)
            // 2. Before confirmation reaches the floating window, user taps Close (X) on PiP!
            floating.simulatePiPSetPlayingForTesting(false)
            h.clock.advanceMs(4)
            floating.simulatePiPWillStopForTesting()
            floating.simulatePiPDidStopForTesting()

            // Flush runnerQueue via currentSnapshot() and release held snapshots.
            let snap = h.composer.runner.currentSnapshot()
            XCTAssertTrue(snap.machine.state.muted, "Runner must remain muted after Close following App Mute")
            XCTAssertTrue(h.capture.muted, "Capture must remain muted")
            XCTAssertEqual(h.muteStateStore.load().muted, true)

            gate.releaseAll()
            await h.assertEventually { h.composer.model.muted && h.capture.muted }
            XCTAssertTrue(h.composer.runner.currentSnapshot().machine.state.muted)
        }
    }

    /// (connected app): An audio interruption whose capture recovers via polling WITHOUT
    /// an `.ended` notification clears the external interruption latch while preserving two-tap;
    /// deliberate unmute (both App button and two-tap PiP Play) works cleanly — also across Stop and Start.
    @MainActor
    func testInterruptionRecoveryWithoutEndedAllowsDeliberateUnmuteAndOverStopStart() async throws {
        // Part A: Same session recovers to `.running` without `handleAudioInterruptionEnded()`.
        do {
            let h = try ConnectedFloatingHarness(enableSimulatedMacReceiver: true)
            defer { h.shutdown() }
            await h.assertLoadedPeer()

            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            h.composer.start()
            _ = try await h.requireLink()
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.deliverSimulatedAudioPacketsToMac(count: 25) }
            await h.assertEventually { floating.displayState == .micOn }
            floating.triggerPostOpenGuardExpiredForTesting()

            h.composer.setMute(true, origin: .appButton)
            await h.assertEventually { h.composer.model.muted && floating.displayState == .muted }

            // Interruption begins (external notification + capture onset + state); NO `.ended` notification ever arrives!
            h.composer.handleAudioInterruptionBegan()
            h.capture.emitInterruptionOnsetOnly()
            h.capture.emitState(.interrupted("Phone call"))
            await h.assertEventually {
                floating.isAudioInterrupted
                    && h.composer.runner.currentSnapshot().isAudioInterrupted
                    && h.composer.model.capture != .running
            }

            // Capture recovers via polling (generation-matched callback + `.running`) without `.ended`.
            h.clock.advanceMs(400)
            h.capture.emitCaptureRecovered()
            h.capture.emitState(.running)
            await h.assertEventually {
                h.composer.model.capture == .running
                    && !h.composer.runner.currentSnapshot().isAudioInterrupted
            }
            h.deliverSimulatedAudioPacketsToMac(count: 25)
            await h.assertEventually {
                !h.composer.runner.currentSnapshot().isAudioInterrupted
                    && !floating.isAudioInterrupted
                    && h.composer.model.isAudioPathActiveToMac
                    && floating.displayState == .muted
            }
            XCTAssertTrue(floating.requiresTwoTapUnmute, "Two-tap requirement must stay after missing-end recovery")
            XCTAssertEqual(floating.playEligibility, .needsTwoTapsToUnmute)

            // First PiP Play arms (`TAP AGAIN TO UNMUTE`), second PiP Play (+400 ms) unmutes!
            floating.simulatePiPSetPlayingForTesting(true)
            XCTAssertTrue(floating.isUnmuteArmed)
            XCTAssertTrue(h.composer.model.muted)

            h.clock.advanceMs(400)
            h.deliverSimulatedAudioPacketsToMac(count: 25)
            floating.simulatePiPSetPlayingForTesting(true)
            await h.assertEventually {
                !h.composer.model.muted && !h.capture.muted && floating.displayState == .micOn
            }

            // Also verify deliberate App Unmute after missing-end recovery!
            h.composer.setMute(true, origin: .appButton)
            await h.assertEventually { h.composer.model.muted }
            h.composer.handleAudioInterruptionBegan()
            h.capture.emitInterruptionOnsetOnly()
            h.capture.emitState(.interrupted("Siri"))
            await h.assertEventually {
                h.composer.runner.currentSnapshot().isAudioInterrupted
                    && h.composer.model.capture != .running
            }
            h.clock.advanceMs(400)
            h.capture.emitCaptureRecovered()
            h.capture.emitState(.running)
            await h.assertEventually {
                h.composer.model.capture == .running
                    && !h.composer.runner.currentSnapshot().isAudioInterrupted
            }
            XCTAssertTrue(h.composer.runner.currentSnapshot().requiresTwoTapUnmute)
            h.composer.setMute(false, origin: .appButton)
            await h.assertEventually { !h.composer.model.muted && !h.capture.muted }
        }

        // Part B: Interruption without `.ended` across Stop -> Start: new Start clears latch, keeps two-tap!
        do {
            let h = try ConnectedFloatingHarness()
            defer { h.shutdown() }
            await h.assertLoadedPeer()

            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            h.composer.start()
            let link1 = try await h.requireLink()
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link1) }
            await h.assertEventually { floating.displayState == .micOn }
            floating.triggerPostOpenGuardExpiredForTesting()

            h.composer.setMute(true, origin: .appButton)
            await h.assertEventually { h.composer.model.muted && floating.displayState == .muted }

            h.composer.handleAudioInterruptionBegan()
            h.capture.emitState(.interrupted("Phone call"))
            await h.assertEventually { floating.isAudioInterrupted }

            // Stop and Start WITHOUT `.ended` notification!
            h.composer.stop()
            await h.assertEventually { !h.composer.model.wanted && floating.displayState == .off }

            h.composer.start()
            let link2 = try await h.requireLink(linkIndex: 1)
            h.clock.advanceMs(200)
            h.sendFreshHealth(on: link2)
            await h.assertEventually {
                h.composer.model.isAudioPathActiveToMac
                    && !h.composer.runner.currentSnapshot().isAudioInterrupted
                    && !floating.isAudioInterrupted
                    && floating.displayState == .muted
            }
            XCTAssertTrue(floating.requiresTwoTapUnmute, "Two-tap requirement must stay over Stop and Start")
            XCTAssertEqual(floating.playEligibility, .needsTwoTapsToUnmute)

            // Two-tap PiP Play works after Stop -> Start!
            floating.simulatePiPSetPlayingForTesting(true)
            XCTAssertTrue(floating.isUnmuteArmed)
            XCTAssertTrue(h.composer.model.muted)

            h.clock.advanceMs(400)
            h.sendFreshHealth(on: link2)
            floating.simulatePiPSetPlayingForTesting(true)
            await h.assertEventually {
                !h.composer.model.muted && !h.capture.muted && floating.displayState == .micOn
            }
        }
    }

    /// Stop followed by PiP Play / Close restore / running-UI App Unmute
    /// before Stop's snapshot reaches the UI MUST be rejected on runnerQueue by epoch + running check.
    /// Meanwhile, the normal app button MAY deliberately unmute while stopped for the next Start.
    @MainActor
    func testPlayAfterStopWithDelayedSnapshotNeverClearsSavedMuteWhileAppButtonMayUnmuteStopped() async throws {
        let holdSnapshots = OSAllocatedUnfairLock<Bool>(initialState: false)
        let heldSnapshots = OSAllocatedUnfairLock<[(SenderRunnerSnapshot, @Sendable (SenderRunnerSnapshot) -> Void)]>(initialState: [])

        let h = try ConnectedFloatingHarness(
            snapshotObserverInterceptor: { next in
                { snap in
                    let shouldHold = holdSnapshots.withLock { $0 }
                    if shouldHold {
                        heldSnapshots.withLock { $0.append((snap, next)) }
                    } else {
                        next(snap)
                    }
                }
            }
        )
        defer { h.shutdown() }
        await h.assertLoadedPeer()

        h.composer.floatingControlEnabled = true
        let floating = try XCTUnwrap(h.composer.floatingControl)
        h.composer.start()
        let link1 = try await h.requireLink()
        floating.simulatePiPOpenForTesting(userInitiated: true)
        await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link1) }
        await h.assertEventually { floating.displayState == .micOn }
        floating.triggerPostOpenGuardExpiredForTesting()

        // Mute cleanly while running.
        h.composer.setMute(true, origin: .appButton)
        await h.assertEventually { h.composer.model.muted && floating.displayState == .muted }
        let runningEpoch = h.composer.runner.currentSnapshot().machine.state.epoch

        // Freeze UI snapshot delivery so both FloatingControl and Compose still see runningEpoch.
        holdSnapshots.withLock { $0 = true }

        // User taps Stop -> runner processes Stop (wanted = false, epoch advances!).
        h.composer.stop()
        let stoppedSnap = h.composer.runner.currentSnapshot()
        XCTAssertFalse(stoppedSnap.machine.state.wanted)
        XCTAssertNotEqual(stoppedSnap.machine.state.epoch, runningEpoch)
        XCTAssertTrue(stoppedSnap.machine.state.muted)

        // While Stop's snapshot has not reached UI yet, PiP Play AND stale running-UI App Unmute fire!
        floating.simulatePiPSetPlayingForTesting(true)
        h.composer.setMute(false, origin: .appButton)
        let afterStaleUnmutes = h.composer.runner.currentSnapshot()
        XCTAssertTrue(afterStaleUnmutes.machine.state.muted, "Play & stale running Unmute after Stop must NOT clear saved mute")
        XCTAssertEqual(h.muteStateStore.load().muted, true)

        // Release snapshots -> UI catches up to Stopped + Muted.
        holdSnapshots.withLock { $0 = false }
        let buffered = heldSnapshots.withLock { list -> [(SenderRunnerSnapshot, @Sendable (SenderRunnerSnapshot) -> Void)] in
            let copy = list
            list.removeAll()
            return copy
        }
        for (snap, next) in buffered { next(snap) }
        await h.assertEventually { !h.composer.model.wanted && h.composer.model.muted && floating.displayState == .off }

        // Next Start MUST begin muted!
        h.composer.start()
        _ = try await h.requireLink(linkIndex: 1)
        XCTAssertEqual(h.capture.mutedAtStart.last, true, "Next Start after Stop+stale Play must begin muted")
        XCTAssertTrue(h.composer.model.muted)

        // Stop again, let UI see Stopped + Muted, then deliberately unmute via the normal App button while stopped!
        h.composer.stop()
        await h.assertEventually { !h.composer.model.wanted && h.composer.model.muted }
        h.composer.setMute(false, origin: .appButton)
        await h.assertEventually { !h.composer.model.muted && !h.muteStateStore.load().muted }

        // Next Start MUST begin unmuted because user deliberately unmuted while seeing Stopped in the app!
        h.composer.start()
        _ = try await h.requireLink(linkIndex: 2)
        XCTAssertEqual(h.capture.mutedAtStart.last, false, "Deliberate App Unmute while stopped sets value for next Start")
        XCTAssertFalse(h.composer.model.muted)
    }

    /// Accepted Mute (and two-tap requirement) are saved by `runnerQueue` BEFORE
    /// confirmation snapshots go out, and `shutdown()` drains pending runnerQueue work before
    /// stopping snapshots so an immediate quit after muting never drops the mute on disk.
    @MainActor
    func testShutdownDrainsQueuedMuteAndTwoTapBeforeDiscardingSnapshots() async throws {
        let suiteName = "do.claude.skymic.shutdown-drain.\(UUID().uuidString)"
        let sharedPeer = PeerRecord(
            id: DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let blockSnapshots = OSAllocatedUnfairLock<Bool>(initialState: false)
        let persistedBeforeSnapshot = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let sharedStore = MuteStateStore(userDefaults: UserDefaults(suiteName: suiteName)!)

        let h1 = try ConnectedFloatingHarness(
            suiteName: suiteName,
            peer: sharedPeer,
            snapshotObserverInterceptor: { next in
                { snap in
                    if snap.machine.state.muted && persistedBeforeSnapshot.withLock({ $0 == nil }) {
                        // Disk store MUST already contain muted == true BEFORE confirmation leaves runner!
                        let onDisk = sharedStore.load().muted
                        persistedBeforeSnapshot.withLock { $0 = onDisk }
                    }
                    if !blockSnapshots.withLock({ $0 }) {
                        next(snap)
                    }
                }
            }
        )
        await h1.assertLoadedPeer()
        h1.composer.start()
        _ = try await h1.requireLink()
        XCTAssertFalse(h1.composer.model.muted)
        XCTAssertEqual(h1.muteStateStore.load(), PersistedMuteState(muted: false, requiresTwoTapUnmute: false))

        // Drop all further UI snapshots (simulating app quitting before snapshot delivery reaches MainActor).
        blockSnapshots.withLock { $0 = true }

        // Queue Mute AND an interruption onset, then IMMEDIATELY shut down without waiting for UI delivery!
        h1.composer.setMute(true, origin: .appButton)
        h1.composer.runner.recordAudioInterruptionBegan()
        h1.shutdown(clearSuite: false)

        // Runner saved before confirmation went out AND drained + persisted final authoritative state on shutdown!
        XCTAssertEqual(persistedBeforeSnapshot.withLock { $0 }, true, "Mute must be persisted before snapshot confirmation goes out")
        XCTAssertEqual(
            sharedStore.load(),
            PersistedMuteState(muted: true, requiresTwoTapUnmute: true),
            "Shutdown must drain runnerQueue and save final authoritative mute + two-tap requirement"
        )

        // Restart in a brand-new composer/runner reading the same store -> restores BOTH muted & two-tap!
        let h2 = try ConnectedFloatingHarness(suiteName: suiteName, peer: sharedPeer)
        defer { h2.shutdown(clearSuite: false) }
        await h2.assertLoadedPeer()
        XCTAssertTrue(h2.composer.model.muted)
        XCTAssertTrue(h2.capture.muted)
        h2.composer.floatingControlEnabled = true
        let f2 = try XCTUnwrap(h2.composer.floatingControl)
        XCTAssertTrue(f2.requiresTwoTapUnmute)
        XCTAssertFalse(f2.isUnmuteArmed)
    }

    /// Cover interruption (`.microphoneCoveredOrMuted`) while the Floating Control
    /// option is OFF is recorded and saved by the capture/runner owner; after recovery and enabling
    /// PiP + waiting 1,500 ms, a single Play stays muted and arms two-tap; a second Play unmutes.
    @MainActor
    func testCoverInterruptionWhilePiPOffPersistsTwoTapAndBlocksSinglePlay() async throws {
        // Part A: `.microphoneCoveredOrMuted` delivered via capture state while PiP option is OFF.
        do {
            let h = try ConnectedFloatingHarness(enableSimulatedMacReceiver: true)
            defer { h.shutdown() }
            await h.assertLoadedPeer()

            XCTAssertFalse(h.composer.floatingControlEnabled)
            XCTAssertNil(h.composer.floatingControl)

            h.composer.start()
            _ = try await h.requireLink()
            h.composer.setMute(true, origin: .appButton)
            await h.assertEventually { h.composer.model.muted && h.capture.muted }
            XCTAssertEqual(h.muteStateStore.load(), PersistedMuteState(muted: true, requiresTwoTapUnmute: false))

            // Smart Folio cover / built-in mic mute interruption while Floating Control option is OFF!
            h.capture.emitState(.microphoneCoveredOrMuted("Smart Folio cover closed"))
            await h.assertEventually {
                if case .microphoneCoveredOrMuted = h.composer.model.capture {
                    return h.muteStateStore.load() == PersistedMuteState(muted: true, requiresTwoTapUnmute: true)
                }
                return false
            }

            // Cover opens -> capture recovers to `.running`, audio path active again (still PiP OFF).
            h.clock.advanceMs(300)
            h.capture.emitState(.running)
            await h.assertEventually { h.composer.model.capture == .running }
            h.deliverSimulatedAudioPacketsToMac(count: 25)
            await h.assertEventually {
                h.composer.model.capture == .running && h.composer.model.isAudioPathActiveToMac
            }
            XCTAssertEqual(h.muteStateStore.load(), PersistedMuteState(muted: true, requiresTwoTapUnmute: true))

            // Now enable PiP, open window, and wait past the 1,500 ms post-open guard!
            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            XCTAssertTrue(floating.requiresTwoTapUnmute, "Two-tap requirement from cover interruption while PiP off must apply")
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.deliverSimulatedAudioPacketsToMac(count: 25) }
            await h.assertEventually { h.composer.model.isAudioPathActiveToMac && floating.displayState == .muted }
            floating.triggerPostOpenGuardExpiredForTesting()
            XCTAssertEqual(floating.playEligibility, .needsTwoTapsToUnmute)

            // ONE Play MUST stay muted and only arm (`TAP AGAIN TO UNMUTE`)!
            floating.simulatePiPSetPlayingForTesting(true)
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertTrue(h.composer.model.muted, "Single Play after cover interruption while PiP was off must NOT unmute")
            XCTAssertTrue(h.capture.muted)
            XCTAssertEqual(h.simulatedMacActiveMuted, true)
            XCTAssertTrue(floating.isUnmuteArmed)
            XCTAssertEqual(floating.lastRenderedFrameSpec?.subtitle, "TAP AGAIN TO UNMUTE")

            // Second Play (+400 ms) unmutes cleanly!
            h.clock.advanceMs(400)
            h.deliverSimulatedAudioPacketsToMac(count: 25)
            floating.simulatePiPSetPlayingForTesting(true)
            await h.assertEventually {
                !h.composer.model.muted
                    && !h.capture.muted
                    && h.simulatedMacActiveMuted == false
                    && floating.displayState == .micOn
                    && !floating.requiresTwoTapUnmute
            }
        }

        // Part B: Rapid cover interruption onset via `capture.onInterruptionOnset` even when
        // `onState` coalesced before reaching MainActor!
        do {
            let h = try ConnectedFloatingHarness()
            defer { h.shutdown() }
            await h.assertLoadedPeer()

            XCTAssertFalse(h.composer.floatingControlEnabled)
            h.composer.start()
            let link = try await h.requireLink()
            h.composer.setMute(true, origin: .appButton)
            await h.assertEventually { h.composer.model.muted }

            // Fire ONLY `onInterruptionOnset` (simulating MicrophoneCapture recording onset on its
            // queue even if a quick cover bounce coalesced `onState` before MainActor ran).
            h.capture.emitInterruptionOnsetOnly()
            await h.assertEventually {
                h.muteStateStore.load() == PersistedMuteState(muted: true, requiresTwoTapUnmute: true)
            }

            h.composer.floatingControlEnabled = true
            let floating = try XCTUnwrap(h.composer.floatingControl)
            floating.simulatePiPOpenForTesting(userInitiated: true)
            await h.advancePastPostOpenGuard { h.sendFreshHealth(on: link) }
            await h.assertEventually { h.composer.model.isAudioPathActiveToMac }
            floating.triggerPostOpenGuardExpiredForTesting()

            floating.simulatePiPSetPlayingForTesting(true)
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertTrue(h.composer.model.muted, "Direct capture interruption onset must block single Play")
            XCTAssertTrue(floating.isUnmuteArmed)
        }
    }
}
