// SPDX-License-Identifier: MIT

import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os
import XCTest
@testable import MicLink

// MARK: - Deterministic Fakes for SenderEffectRunner

private final class FakeSenderClock: SenderMonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentMs: UInt64

    init(startMs: UInt64 = 1_000) {
        self.currentMs = startMs
    }

    func nowMs() -> UInt64 {
        lock.withLock { currentMs }
    }

    func advance(by ms: UInt64) {
        lock.withLock { currentMs += ms }
    }

    func set(_ ms: UInt64) {
        lock.withLock { currentMs = ms }
    }
}

private final class FakeSenderAlarmScheduler: SenderAlarmScheduling, @unchecked Sendable {
    struct Entry {
        let scheduled: ScheduledSenderAlarm
        let onWake: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var entries: [ScheduledSenderAlarm: Entry] = [:]
    private(set) var armedHistory: [ScheduledSenderAlarm] = []
    private(set) var cancelledHistory: [ScheduledSenderAlarm] = []

    var activeAlarms: [ScheduledSenderAlarm] {
        lock.withLock { Array(entries.keys) }
    }

    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {
        let key = ScheduledSenderAlarm(epoch: epoch, alarm: alarm)
        lock.withLock {
            entries[key] = Entry(scheduled: key, onWake: onWake)
            armedHistory.append(key)
        }
    }

    func cancel(epoch: UInt64, alarm: Alarm) {
        let key = ScheduledSenderAlarm(epoch: epoch, alarm: alarm)
        lock.withLock {
            _ = entries.removeValue(forKey: key)
            cancelledHistory.append(key)
        }
    }

    func drainDueAlarms(nowMs: UInt64) -> [ScheduledSenderAlarm] {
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

    func fireNextDue(clock: FakeSenderClock) -> Bool {
        let next: Entry? = lock.withLock {
            let sorted = entries.values.sorted { lhs, rhs in
                if lhs.scheduled.alarm.dueMs != rhs.scheduled.alarm.dueMs {
                    return lhs.scheduled.alarm.dueMs < rhs.scheduled.alarm.dueMs
                }
                return lhs.scheduled.alarm.token < rhs.scheduled.alarm.token
            }
            return sorted.first
        }
        guard let next else { return false }
        if clock.nowMs() < next.scheduled.alarm.dueMs {
            clock.set(next.scheduled.alarm.dueMs)
        }
        next.onWake()
        return true
    }

    func cancelAll() {
        lock.withLock { entries.removeAll() }
    }
}

private final class FakeSenderCapture: SenderCaptureDriving, @unchecked Sendable {
    private let lock = NSLock()
    var onState: (@MainActor @Sendable (CaptureState) -> Void)?
    var onInterruptionOnset: (@Sendable (UInt64) -> Void)?
    var onCaptureRecovered: (@Sendable (UInt64) -> Void)?
    private var interruptionGen: UInt64 = 0
    private var _muted: Bool = false
    private var _muteHistory: [Bool] = []
    var muted: Bool {
        get { lock.withLock { _muted } }
        set {
            lock.withLock {
                _muted = newValue
                _muteHistory.append(newValue)
            }
        }
    }
    var muteHistory: [Bool] { lock.withLock { _muteHistory } }
    func resetMuteHistory(seedCurrent: Bool = true) {
        lock.withLock {
            _muteHistory = seedCurrent ? [_muted] : []
        }
    }
    var levelDBFS: Float = -15.0
    var isSimulatorToneEnabled: Bool

    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var retryCount = 0
    private(set) var startedSettings: [CaptureSettings] = []
    private(set) var mutedAtStart: [Bool] = []
    private(set) var appliedSettings: [CaptureSettings] = []
    var startError: Error?
    var autoEmitRunningOnStart = true

    init(isSimulatorToneEnabled: Bool = true) {
        self.isSimulatorToneEnabled = isSimulatorToneEnabled
    }

    func setAppActive(_ active: Bool) {}

    func start(_ settings: CaptureSettings) throws {
        let (cb, shouldAutoRun): ((@MainActor @Sendable (CaptureState) -> Void)?, Bool) = try lock.withLock {
            startCount += 1
            startedSettings.append(settings)
            mutedAtStart.append(_muted)
            if let err = startError { throw err }
            return (onState, autoEmitRunningOnStart)
        }
        if shouldAutoRun, let cb {
            Task { @MainActor in
                cb(.running)
            }
        }
    }

    func apply(_ settings: CaptureSettings) {
        lock.withLock { appliedSettings.append(settings) }
    }

    func retryNow() {
        lock.withLock { retryCount += 1 }
    }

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

    @discardableResult
    func emitInterruptionOnset() -> UInt64 {
        let (cb, gen) = lock.withLock { () -> ((@Sendable (UInt64) -> Void)?, UInt64) in
            interruptionGen &+= 1
            return (onInterruptionOnset, interruptionGen)
        }
        cb?(gen)
        return gen
    }

    func emitCaptureRecovered(gen: UInt64? = nil) {
        let (cb, resolvedGen) = lock.withLock { (onCaptureRecovered, gen ?? interruptionGen) }
        cb?(resolvedGen)
    }
}

private final class FakeSenderSignalingChannel: SenderSignalingChannelHandle, @unchecked Sendable {
    let boundary: LinkBoundary
    private let lock = NSLock()
    private(set) var closed = false
    private(set) var negotiatedSessions: [UUID] = []
    var negotiateHandler: @Sendable (UUID, Data) async -> Result<Data, SignalFailure>

    init(
        boundary: LinkBoundary,
        negotiateHandler: @escaping @Sendable (UUID, Data) async -> Result<Data, SignalFailure>
    ) {
        self.boundary = boundary
        self.negotiateHandler = negotiateHandler
    }

    func negotiate(session: UUID, offerSDP: Data, timeoutMs: UInt64) async -> Result<Data, SignalFailure> {
        lock.withLock { negotiatedSessions.append(session) }
        return await negotiateHandler(session, offerSDP)
    }

    func close() async {
        lock.withLock { closed = true }
    }
}

private final class FakeSenderSignaling: SenderSignalingClientDriving, @unchecked Sendable {
    private let lock = NSLock()
    var openHandler: @Sendable (PeerRecord, SignalingOpenHandle) async -> Result<any SenderSignalingChannelHandle, SignalFailure>
    var pairHandler: (@Sendable (PairingEndpoint, PairingCode, any PairingStore, SignalingOpenHandle) async -> PairingClientResult)?
    private(set) var openCalls = 0

    init(
        boundary: LinkBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11),
        answerSDP: Data = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)
    ) {
        self.openHandler = { _, _ in
            let ch = FakeSenderSignalingChannel(boundary: boundary) { _, _ in .success(answerSDP) }
            return .success(ch)
        }
    }

    func openSession(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore,
        timeoutMs: UInt64,
        handle: SignalingOpenHandle
    ) async -> Result<any SenderSignalingChannelHandle, SignalFailure> {
        lock.withLock { openCalls += 1 }
        return await openHandler(peer, handle)
    }

    func pair(
        endpoint: PairingEndpoint,
        code: PairingCode,
        localID: DeviceID,
        localName: String,
        store: any PairingStore,
        handle: SignalingOpenHandle
    ) async -> PairingClientResult {
        let handler = lock.withLock { pairHandler }
        if let handler {
            return await handler(endpoint, code, store, handle)
        }
        return .failed(.cancelled)
    }
}

private final class FakeSenderRTCLink: SenderRTCLinkHandle, @unchecked Sendable {
    let id: UUID
    let boundary: LinkBoundary
    private let lock = NSLock()
    var onEvent: (@Sendable (LinkEvent) -> Void)?
    var lastStatistics: RTCStatisticsSnapshot?
    var lastNegotiatedCodec: NegotiatedAudioCodec?
    private var _deliveredPCMCallbacks: Int64 = 0
    private var _deliveredPCMFrames: Int64 = 0
    private var _outboundRTPPacketsSent: UInt64 = 0

    var deliveredPCMCallbacks: Int64 {
        get { lock.withLock { _deliveredPCMCallbacks } }
        set { lock.withLock { _deliveredPCMCallbacks = newValue } }
    }
    var deliveredPCMFrames: Int64 {
        get { lock.withLock { _deliveredPCMFrames } }
        set { lock.withLock { _deliveredPCMFrames = newValue } }
    }
    var outboundRTPPacketsSent: UInt64 {
        get { lock.withLock { _outboundRTPPacketsSent } }
        set { lock.withLock { _outboundRTPPacketsSent = newValue } }
    }

    private(set) var gateHistory: [Bool] = []
    private(set) var sentControls: [Control] = []
    private(set) var closedReasons: [SignalFailure] = []
    private(set) var recheckCount = 0

    var offerSDP = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)
    var prepareResult: Result<Data, SignalFailure>?
    var prepareHandler: (@Sendable (FakeSenderRTCLink) async -> Result<Data, SignalFailure>)?
    var applyResult: Result<Void, SignalFailure> = .success(())
    var applyHandler: (@Sendable (FakeSenderRTCLink, Data) async -> Result<Void, SignalFailure>)?
    var onClose: (@Sendable (SignalFailure) -> Void)?
    var onSendControl: (@Sendable (Control) -> Void)?
    var sendControlSucceeds = true

    init(id: UUID, boundary: LinkBoundary) {
        self.id = id
        self.boundary = boundary
    }

    func prepareOffer() async -> Result<Data, SignalFailure> {
        if let handler = lock.withLock({ prepareHandler }) {
            return await handler(self)
        }
        return prepareResult ?? .success(offerSDP)
    }

    func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure> {
        if let handler = lock.withLock({ applyHandler }) {
            return await handler(self, answerData)
        }
        return applyResult
    }

    func setGate(_ open: Bool) {
        lock.withLock { gateHistory.append(open) }
    }

    func sendControl(_ control: Control) -> Bool {
        let hook = lock.withLock { () -> (@Sendable (Control) -> Void)? in
            sentControls.append(control)
            return onSendControl
        }
        hook?(control)
        return sendControlSucceeds
    }

    func recheckBoundary() {
        lock.withLock { recheckCount += 1 }
    }

    func close(reason: SignalFailure) {
        let hook = lock.withLock { () -> (@Sendable (SignalFailure) -> Void)? in
            closedReasons.append(reason)
            return onClose
        }
        hook?(reason)
    }

    func emit(_ event: LinkEvent) {
        let cb = lock.withLock { onEvent }
        cb?(event)
    }
}

private final class FakeSenderRTCLinkFactory: SenderRTCLinkCreating, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var createdLinks: [FakeSenderRTCLink] = []
    var onCreate: (@Sendable (FakeSenderRTCLink) -> Void)?

    func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
        let link = FakeSenderRTCLink(id: id, boundary: boundary)
        let hook: (@Sendable (FakeSenderRTCLink) -> Void)? = lock.withLock {
            createdLinks.append(link)
            return onCreate
        }
        hook?(link)
        return link
    }

    func link(for id: UUID) -> FakeSenderRTCLink? {
        lock.withLock { createdLinks.first(where: { $0.id == id }) }
    }

    func releaseCreatedLinks() {
        lock.withLock { createdLinks.removeAll() }
    }
}

// MARK: - Tests

final class SenderEffectRunnerTests: XCTestCase {
    private static let isSlowMachine = ProcessInfo.processInfo.environment["SKYMIC_SLOW_MACHINE"] == "1"
    private let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
    private let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
    private let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11)

    private func makePeer(revision: UUID = UUID()) -> PeerRecord {
        PeerRecord(
            id: macID,
            revision: revision,
            name: "Studio Mac",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 15.0,
        _ predicate: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilMain(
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

    func testFullConnectToSendingSkipsPermissionInSimulatorToneMode() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 5_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()
        let permCalls = OSAllocatedUnfairLock(initialState: 0)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms,
            requestRecordPermission: {
                permCalls.withLock { $0 += 1 }
                return true
            }
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        // Wait until link reaches `.verifying` after open -> create -> prepare -> negotiate -> applyAnswer.
        let reachedVerifying = await waitUntil {
            runner.currentSnapshot().machine.state.staged?.phase == .verifying
        }
        XCTAssertTrue(reachedVerifying)
        XCTAssertEqual(permCalls.withLock { $0 }, 0, "Simulator tone mode must never request microphone permission")

        let stagedID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let fakeLink = try XCTUnwrap(rtcFactory.link(for: stagedID))

        // Deliver verified transport and open control channel.
        fakeLink.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        fakeLink.emit(.channelOpen)

        let sentState = await waitUntil {
            fakeLink.sentControls.contains {
                if case .state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sentState)
        XCTAssertEqual(fakeLink.gateHistory, [true], "SenderMachine must open gate only after positive boundary verification")

        // Mac reports selected health with advancing rx packets.
        clock.advance(by: 100)
        fakeLink.emit(.control(.health(seq: 1, ack: 1, rx: 12, selected: true, output: true)))

        let becameSending = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.machine.isConnected && snap.machine.isSending(at: clock.nowMs())
        }
        XCTAssertTrue(becameSending)
        XCTAssertEqual(runner.currentSnapshot().machine.state.active?.id, stagedID)
        XCTAssertNil(runner.currentSnapshot().machine.state.staged)

        // Diagnostics export contains monotonic timestamps, state transitions, connect steps, packet count, and zero key material.
        let diagText = runner.diagnosticsSnapshot().exportText()
        XCTAssertTrue(diagText.contains("mac_rx=12"))
        XCTAssertTrue(diagText.contains("simulator_tone: true"))
        XCTAssertFalse(diagText.contains("abababab"))
        XCTAssertFalse(diagText.contains("v=0"))
    }

    func testTwentyStopStartCyclesCleanUpOldLinksAndIgnoreStaleCallbacks() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 10_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))

        for cycle in 1...20 {
            clock.advance(by: 50)
            runner.sendSync(.start(peer.id, revision: peer.revision))
            let reachedVerifying = await waitUntil {
                runner.currentSnapshot().machine.state.staged?.phase == .verifying
            }
            XCTAssertTrue(reachedVerifying, "Cycle \(cycle) did not reach verifying")

            let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
            let link = try XCTUnwrap(rtcFactory.link(for: linkID))
            link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
            link.emit(.channelOpen)
            let sentInitial = await waitUntil { !link.sentControls.isEmpty }
            XCTAssertTrue(sentInitial, "Cycle \(cycle) did not send initial state")

            clock.advance(by: 50)
            link.emit(.control(.health(seq: 1, ack: 1, rx: UInt64(cycle * 5), selected: true, output: true)))
            let connected = await waitUntil { runner.currentSnapshot().machine.isConnected }
            XCTAssertTrue(connected, "Cycle \(cycle) did not connect")

            // Stop and fire a stale callback on the disposed link.
            runner.sendSync(.stop)
            link.emit(.control(.health(seq: 2, ack: 1, rx: UInt64(cycle * 10), selected: true, output: true)))
            XCTAssertFalse(runner.currentSnapshot().machine.state.wanted)
            XCTAssertNil(runner.currentSnapshot().machine.state.active)
            XCTAssertNil(runner.currentSnapshot().machine.state.staged)
            XCTAssertTrue(alarms.activeAlarms.isEmpty, "Cycle \(cycle) left stale alarms armed after Stop")
        }

        XCTAssertEqual(capture.startCount, 20)
        XCTAssertEqual(capture.stopCount, 20)
        XCTAssertEqual(rtcFactory.createdLinks.count, 20)
    }

    func testDueAlarmsProcessInDeadlineTokenOrderAndTriggerRecovery() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 1_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkAID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        clock.advance(by: 50)
        linkA.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let connected = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(connected)

        // Advance past the 3000 ms report/audio watchdog without any fresh health reports.
        clock.advance(by: Timing.senderAudioDeadlineMs + 10)
        // Sending any later event drains due alarms BEFORE processing the later event.
        runner.sendSync(.foreground(true))

        let startedReplacement = await waitUntil {
            guard let staged = runner.currentSnapshot().machine.state.staged else { return false }
            return staged.id != linkAID && staged.phase == .verifying
        }
        XCTAssertTrue(startedReplacement, "Watchdog expiry must open replacement link B while keeping A")

        let linkBID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkB = try XCTUnwrap(rtcFactory.link(for: linkBID))
        linkB.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkB.emit(.channelOpen)
        _ = await waitUntil { !linkB.sentControls.isEmpty }
        clock.advance(by: 50)
        linkB.emit(.control(.health(seq: 1, ack: 1, rx: 5, selected: true, output: true)))

        let switchedToB = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.active?.id == linkBID && st.staged == nil
        }
        XCTAssertTrue(switchedToB, "Winning link B must replace incumbent A")
        let linkAClosed = await waitUntil { !linkA.closedReasons.isEmpty }
        XCTAssertTrue(linkAClosed, "Loser link A must be closed once B wins")
    }

    func testSimulatorToneEnabledInSimulatorBuild() {
        #if targetEnvironment(simulator)
        XCTAssertTrue(MicrophoneCapture.isSimulatorToneEnabled)
        #endif
    }

    func testSuspendedPermissionPreservesMuteVoiceProcessingAndBluetoothChanges() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 2_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: false)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let permissionEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let permissionContinuation = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms,
            requestRecordPermission: {
                await withCheckedContinuation { cont in
                    permissionContinuation.withLock { $0 = cont }
                    permissionEntered.withLock { $0 = true }
                }
            }
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        // Start with initial unmuted, voiceProcessing=.off, bluetoothMic=false.
        runner.sendSync(.settings(CaptureSettings(voiceProcessing: .off, bluetoothMic: false)))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let entered = await waitUntil { permissionEntered.withLock { $0 } }
        XCTAssertTrue(entered)
        XCTAssertEqual(capture.startCount, 0)

        // While permission is suspended, change all three wanted values!
        runner.sendSync(.mute(true))
        runner.sendSync(.settings(CaptureSettings(voiceProcessing: .on, bluetoothMic: true)))
        _ = runner.currentSnapshot() // flush runnerQueue

        // Grant permission now.
        let cont = permissionContinuation.withLock { c -> CheckedContinuation<Bool, Never>? in
            let v = c; c = nil; return v
        }
        cont?.resume(returning: true)

        let started = await waitUntil { capture.startCount == 1 }
        XCTAssertTrue(started)
        XCTAssertEqual(capture.mutedAtStart, [true], "Permission completion must not undo mute")
        XCTAssertTrue(capture.muted, "Capture unit must remain muted after permission grant")
        XCTAssertEqual(
            capture.startedSettings,
            [CaptureSettings(voiceProcessing: .on, bluetoothMic: true)],
            "Permission completion must start capture with the latest voice-processing and Bluetooth settings"
        )
    }

    @MainActor
    func testLinkedCaptureDiagnosticsObservesSingleCaptureWithoutStartingOrWritingFiles() async throws {
        // NEVER delete existing Application Support data; record its prior presence
        // and contents and prove the full running -> diagnostics -> dismiss -> stop lifecycle
        // leaves it completely untouched.
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let resultsFile = appSupport.appendingPathComponent("SkyMic/capture-results.json")
        let existedBefore = FileManager.default.fileExists(atPath: resultsFile.path)
        let contentsBefore: Data? = existedBefore ? try Data(contentsOf: resultsFile) : nil

        #if DEBUG
        MicrophoneCapture.resetResourceHighWaterMarks()
        #endif

        let singleCapture = MicrophoneCapture()
        let observer = LinkedCaptureDiagnosticsObserver(capture: singleCapture)
        let captureDriver = ProductionSenderCaptureDriver(capture: singleCapture)

        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: captureDriver,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 1_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer {
            observer.detach()
            runner.shutdown()
        }

        // Before Start: presenting diagnostics does not start any capture unit.
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .off, muted: false)
        let gotIdle = await waitUntilMain { observer.lastAppliedGeneration >= 1 }
        XCTAssertTrue(gotIdle)
        XCTAssertEqual(observer.runningCaptureUnits, 0)
        XCTAssertEqual(observer.maxRunningCaptureUnits, 0)

        // Start sender -> single linked capture enters running (simulator tone on simulator).
        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let captureRunning = await waitUntil { runner.currentSnapshot().machine.state.capture == .running }
        XCTAssertTrue(captureRunning)

        // Present/refresh diagnostics while capture is running: strictly 1 capture unit!
        let genBeforeRunRefresh = observer.lastAppliedGeneration
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: false)
        let gotRunning = await waitUntilMain { observer.lastAppliedGeneration > genBeforeRunRefresh }
        XCTAssertTrue(gotRunning)
        XCTAssertEqual(observer.runningCaptureUnits, 1)
        XCTAssertEqual(observer.maxRunningCaptureUnits, 1)

        // Dismiss diagnostics, then tap Stop on sender -> capture stops cleanly with zero leftover units.
        observer.detach()
        runner.sendSync(.stop)
        let stopped = await waitUntil {
            !runner.currentSnapshot().machine.state.wanted
                && captureDriver.runningCaptureUnitCount == 0
        }
        XCTAssertTrue(stopped)
        #if DEBUG
        XCTAssertEqual(MicrophoneCapture.resourceCounters().runningCaptureUnits, 0)
        XCTAssertEqual(MicrophoneCapture.resourceCounters().maxRunningCaptureUnits, 1)
        #endif

        // Assert pre-existing capture-results.json state is 100% preserved (never created or modified).
        XCTAssertEqual(
            FileManager.default.fileExists(atPath: resultsFile.path),
            existedBefore,
            "Linked capture diagnostics must never create or delete capture-results.json"
        )
        if existedBefore {
            XCTAssertEqual(try Data(contentsOf: resultsFile), contentsBefore)
        }
    }

    @MainActor
    func testCancellingPairingAfterLocalCommitStillReconcilesKeychainAndHaltsLiveLink() async throws {
        let store = InMemoryPairingStore()
        let peerA = makePeer()
        let peerBID = DeviceID(bytes: Array(UInt8(0x41)...UInt8(0x50)))!
        let peerB = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B",
            key: Data(repeating: 0xCD, count: 32),
            endpoint: "100.64.10.2:47611"
        )!
        try store.replaceLocal(peerA)

        let clock = FakeSenderClock(startMs: 5_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )

        var lastPairingModel: PairingFlowModel?
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: signaling,
            onPairingModelChanged: { lastPairingModel = $0 },
            onPeerUpdated: { _, _ in },
            onDismissRequested: {}
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedA = await waitUntil { controller.currentPeer?.revision == peerA.revision }
        XCTAssertTrue(loadedA)

        // Start sending to Peer A.
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peerA.id, revision: peerA.revision))
        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkAID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        clock.advance(by: 50)
        linkA.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let sendingA = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(sendingA)

        // Pair with B: SignalingClient commits B locally, then waits until cancel before returning unconfirmedPairDone.
        let committedB = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseReturn = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let pairBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.2", index: 11)
        signaling.pairHandler = { _, _, st, _ in
            try? st.replaceLocal(peerB)
            committedB.withLock { $0 = true }
            await withCheckedContinuation { cont in
                releaseReturn.withLock { $0 = cont }
            }
            return .completedUnconfirmedPairDone(revision: peerB.revision, boundary: pairBoundary, deliveryFailure: .cancelled)
        }

        controller.openPairing()
        controller.submitEntry(address: "100.64.10.2:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination step")
        }

        let didCommitB = await waitUntil { committedB.withLock { $0 } }
        XCTAssertTrue(didCommitB)

        // User interactively dismisses/cancels BEFORE SignalingClient returns!
        controller.handleSheetDismissed()
        let stepAtDismiss = lastPairingModel?.step

        // Now SignalingClient returns `.completedUnconfirmedPairDone`.
        releaseReturn.withLock { c -> CheckedContinuation<Void, Never>? in let v = c; c = nil; return v }?.resume()

        // Credential MUST reconcile to B and halt the live link to A!
        let haltedAndUpdated = await waitUntil {
            controller.currentPeer?.revision == peerB.revision
                && runner.currentSnapshot().machine.state.revision == peerB.revision
                && !runner.currentSnapshot().machine.state.wanted
                && runner.currentSnapshot().machine.state.active == nil
        }
        XCTAssertTrue(haltedAndUpdated, "Post-commit cancellation must still reconcile Keychain and halt superseded link A")
        XCTAssertEqual(lastPairingModel?.step, stepAtDismiss, "Cancelled attempt must not update dismissed UI presentation")
    }

    @MainActor
    func testPairingCommitDoesNotFallBackToArbitraryActiveCredentialWhenExpectedMissing() async throws {
        let store = InMemoryPairingStore()
        let peerA = makePeer()
        try store.replaceLocal(peerA)

        let signaling = FakeSenderSignaling(boundary: boundary)
        let missingRevision = UUID()
        signaling.pairHandler = { _, _, _, _ in
            // Store still only holds peerA; missingRevision is absent!
            return .completed(revision: missingRevision, boundary: self.boundary)
        }

        let deliveredRevisions = OSAllocatedUnfairLock<[UUID?]>(initialState: [])
        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { rev in deliveredRevisions.withLock { $0.append(rev) } },
            onStoreFailed: { _ in }
        )
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: signaling,
            onPairingModelChanged: { _ in },
            onPeerUpdated: { _, _ in },
            onDismissRequested: {},
            metadataRetryBaseDelayMs: 30
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedA = await waitUntilMain { controller.currentPeer?.revision == peerA.revision }
        XCTAssertTrue(loadedA)

        controller.openPairing()
        controller.submitEntry(address: "100.64.10.1:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }

        let settled = await waitUntil {
            if case .result = controller.pairingModel.step { return true }
            return false
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(
            controller.pairingModel.step,
            .result(.storageFailed),
            "Must NOT report paired using an arbitrary other active credential when expectedRevision is missing"
        )
        XCTAssertEqual(controller.currentPeer?.revision, peerA.revision)
        XCTAssertEqual(deliveredRevisions.withLock { $0.last ?? nil }, peerA.revision)
    }

    func testProductionAlarmSchedulerSuspendedWakeStillDrainsDueWatchdogBeforeLateHealth() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 1_000)
        // Use the REAL production DispatchAlarmScheduler!
        let realScheduler = DispatchAlarmScheduler(clock: clock, label: "test.sender.alarms")
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let wakeSuspended = DispatchSemaphore(value: 0)
        let releaseWake = DispatchSemaphore(value: 0)
        let suspendNextReportWake = OSAllocatedUnfairLock<Bool>(initialState: false)

        realScheduler.testingBeforeWakeDelivery = { scheduled in
            guard scheduled.alarm.kind == .report || scheduled.alarm.kind == .audio else { return }
            let shouldPause = suspendNextReportWake.withLock { flag -> Bool in
                guard flag else { return false }
                flag = false
                return true
            }
            if shouldPause {
                wakeSuspended.signal()
                _ = releaseWake.wait(timeout: .now() + .seconds(15))
            }
        }

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: realScheduler
        )
        defer {
            releaseWake.signal()
            runner.shutdown()
        }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkAID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        clock.advance(by: 50)
        linkA.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let connected = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(connected)

        // Arm the suspension hook and trigger an immediate real timer wakeup by advancing past deadline
        // and arming a 0ms-delay alarm on the real scheduler (or waiting for the watchdog timer).
        // Re-arm a short due alarm via real scheduler at exact watchdog dueMs:
        let activeAlarm = try XCTUnwrap(
            runner.currentSnapshot().machine.state.alarms.first(where: { $0.kind == .audio || $0.kind == .report })
        )
        suspendNextReportWake.withLock { $0 = true }
        // Advance clock past dueMs and trigger a real DispatchSourceTimer with 0ms delay for the exact alarm.
        clock.set(activeAlarm.dueMs + 5)
        realScheduler.arm(epoch: runner.currentSnapshot().machine.state.epoch, alarm: activeAlarm) { [weak runner] in
            runner?.send(.foreground(true))
        }
        // Wait until the real timer queue HAS FIRED and is suspended right before runner execution!
        XCTAssertEqual(wakeSuspended.wait(timeout: .now() + .seconds(15)), .success)

        // While wake delivery is suspended, a late health packet arrives!
        // Because the timer did NOT remove its entry, `drainDueAlarms` MUST fire the due
        // watchdog BEFORE the late health packet, initiating replacement link B!
        let openCallsBefore = signaling.openCalls
        runner.sendSync(.link(epoch: runner.currentSnapshot().machine.state.epoch, id: linkAID, .control(.health(seq: 2, ack: 1, rx: 20, selected: true, output: true))))

        let openedReplacement = await waitUntil { signaling.openCalls > openCallsBefore }
        XCTAssertTrue(openedReplacement, "Due watchdog must fire before late health event even when timer wake is suspended")

        // Release suspended wake and confirm no duplicate firing or crash.
        releaseWake.signal()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertGreaterThan(signaling.openCalls, openCallsBefore)
    }

    func testShutdownInvalidatesPendingPermissionGrantAndPreventsLateCaptureStart() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 1_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: false)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let permissionEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let permissionCont = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms,
            requestRecordPermission: {
                await withCheckedContinuation { cont in
                    permissionCont.withLock { $0 = cont }
                    permissionEntered.withLock { $0 = true }
                }
            }
        )

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let entered = await waitUntil { permissionEntered.withLock { $0 } }
        XCTAssertTrue(entered)

        // Shutdown BEFORE permission resolves (idempotent if called twice).
        runner.shutdown()
        runner.shutdown()

        // Permission resolves AFTER shutdown: capture MUST NEVER start!
        permissionCont.withLock { c -> CheckedContinuation<Bool, Never>? in let v = c; c = nil; return v }?.resume(returning: true)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(capture.startCount, 0, "Pending permission grant after shutdown must never start capture")
    }

    func testPreparedAndAppliedDeliverExactlyOnceAcrossTaskAndCallbackInBothOrders() async throws {
        // Order A: Task returns first, THEN callback fires duplicate (with failure that would kill link if not dropped).
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let clock = FakeSenderClock(startMs: 1_000)
            let alarms = FakeSenderAlarmScheduler()
            let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
            let signaling = FakeSenderSignaling(boundary: boundary)
            let rtcFactory = FakeSenderRTCLinkFactory()

            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: capture,
                signaling: signaling,
                rtcFactory: rtcFactory,
                clock: clock,
                alarmScheduler: alarms
            )
            defer { runner.shutdown() }

            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))

            let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
            XCTAssertTrue(reachedVerifying)
            let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
            let link = try XCTUnwrap(rtcFactory.link(for: linkID))

            let preparedBefore = runner.diagnosticsSnapshot().entries.filter { $0.detail.contains("prepared ok=") }.count
            let appliedBefore = runner.diagnosticsSnapshot().entries.filter { $0.detail.contains("applied ok=") }.count
            XCTAssertEqual(preparedBefore, 1)
            XCTAssertEqual(appliedBefore, 1)

            // Duplicate callback emissions AFTER task completion must be ignored!
            link.emit(.prepared(.failure(.internalError)))
            link.emit(.applied(.failure(.internalError)))
            try? await Task.sleep(for: .milliseconds(30))

            let preparedAfter = runner.diagnosticsSnapshot().entries.filter { $0.detail.contains("prepared ok=") }.count
            let appliedAfter = runner.diagnosticsSnapshot().entries.filter { $0.detail.contains("applied ok=") }.count
            XCTAssertEqual(preparedAfter, 1, "Duplicate .prepared callback after Task must be dropped")
            XCTAssertEqual(appliedAfter, 1, "Duplicate .applied callback after Task must be dropped")
            XCTAssertEqual(runner.currentSnapshot().machine.state.staged?.phase, .verifying)
        }

        // Order B: Callback fires first INSIDE prepareOffer/applyAnswer, THEN Task returns duplicate failure!
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let clock = FakeSenderClock(startMs: 1_000)
            let alarms = FakeSenderAlarmScheduler()
            let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
            let signaling = FakeSenderSignaling(boundary: boundary)
            let rtcFactory = FakeSenderRTCLinkFactory()

            let prepareReturned = OSAllocatedUnfairLock<Bool>(initialState: false)
            let applyReturned = OSAllocatedUnfairLock<Bool>(initialState: false)
            rtcFactory.onCreate = { link in
                link.prepareHandler = { l in
                    l.emit(.prepared(.success(l.offerSDP)))
                    try? await Task.sleep(for: .milliseconds(15))
                    prepareReturned.withLock { $0 = true }
                    return .failure(.internalError) // duplicate Task return after callback
                }
                link.applyHandler = { l, _ in
                    l.emit(.applied(.success(())))
                    try? await Task.sleep(for: .milliseconds(15))
                    applyReturned.withLock { $0 = true }
                    return .failure(.internalError) // duplicate Task return after callback
                }
            }

            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: capture,
                signaling: signaling,
                rtcFactory: rtcFactory,
                clock: clock,
                alarmScheduler: alarms
            )
            defer { runner.shutdown() }

            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))

            let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
            XCTAssertTrue(reachedVerifying)
            let duplicateTasksReturned = await waitUntil(timeoutSeconds: 15.0) {
                prepareReturned.withLock { $0 } && applyReturned.withLock { $0 }
            }
            XCTAssertTrue(duplicateTasksReturned)
            // Yield so the duplicate Task continuations can enqueue onto runnerQueue, then fence runnerQueue.
            for _ in 0..<10 { await Task.yield() }
            _ = runner.currentSnapshot()

            let preparedAfterB = runner.diagnosticsSnapshot().entries.filter { $0.detail.contains("prepared ok=") }.count
            let appliedAfterB = runner.diagnosticsSnapshot().entries.filter { $0.detail.contains("applied ok=") }.count
            XCTAssertEqual(preparedAfterB, 1, "Duplicate .prepared Task after callback must be dropped")
            XCTAssertEqual(appliedAfterB, 1, "Duplicate .applied Task after callback must be dropped")
            XCTAssertEqual(runner.currentSnapshot().machine.state.staged?.phase, .verifying)
        }
    }

    func testExportedDiagnosticsAndPairingStepRedactNetworkIdentifiersAndCodes() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 1_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkPrefix = String(linkID.uuidString.prefix(8))
        let revPrefix = String(peer.revision.uuidString.prefix(8))

        let exported = runner.diagnosticsSnapshot().exportText()
        XCTAssertTrue(exported.contains("link-1"), "Exported diagnostics should use opaque link-N aliases")
        XCTAssertFalse(exported.contains("100.64.10.1"), "Exported diagnostics must not expose Tailscale IPv4 addresses")
        XCTAssertFalse(exported.contains("if=11"), "Exported diagnostics must not expose interface indices")
        XCTAssertFalse(exported.contains(linkPrefix), "Exported diagnostics must not expose raw link UUID prefixes")
        XCTAssertFalse(exported.contains(revPrefix), "Exported diagnostics must not expose credential revision prefixes")
        XCTAssertFalse(exported.contains("v=0"), "Exported diagnostics must not expose SDP")

        // PairingStep redaction & caseName.
        let secretCode = "7H9K-2M4P-6Q8R"
        let step = PairingStep.entry(addressText: "100.64.10.1:47611", codeText: secretCode)
        XCTAssertEqual(step.caseName, "entry")
        XCTAssertFalse("\(step)".contains(secretCode), "PairingStep description must never leak codeText")
        XCTAssertFalse("\(step)".contains("100.64.10.1"), "PairingStep description must never leak endpoint")
        XCTAssertFalse(String(reflecting: step).contains(secretCode), "PairingStep debugDescription must never leak codeText")
    }

    func testKeptCallbackFromClosedEpochDoesNotAffectNewEpoch() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 1_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let reachedVerifyingA = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifyingA)
        let linkAID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        // Keep the exact callback closure reference BEFORE Stop clears `linkA.onEvent = nil`!
        let keptCallbackFromEpoch1 = try XCTUnwrap(linkA.onEvent)

        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        clock.advance(by: 50)
        linkA.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let connectedA = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(connectedA)

        // Stop epoch 1 and start epoch 2 -> connect link B.
        runner.sendSync(.stop)
        clock.advance(by: 50)
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let reachedVerifyingB = await waitUntil {
            guard let id = runner.currentSnapshot().machine.state.staged?.id else { return false }
            return id != linkAID && runner.currentSnapshot().machine.state.staged?.phase == .verifying
        }
        XCTAssertTrue(reachedVerifyingB)
        let linkBID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkB = try XCTUnwrap(rtcFactory.link(for: linkBID))
        linkB.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkB.emit(.channelOpen)
        _ = await waitUntil { !linkB.sentControls.isEmpty }
        clock.advance(by: 50)
        linkB.emit(.control(.health(seq: 1, ack: 1, rx: 20, selected: true, output: true)))
        let connectedB = await waitUntil { runner.currentSnapshot().machine.isConnected && runner.currentSnapshot().machine.state.active?.id == linkBID }
        XCTAssertTrue(connectedB)

        // Directly invoke the KEPT callback from closed epoch 1 with every destructive event!
        keptCallbackFromEpoch1(.closed(.boundaryViolation))
        keptCallbackFromEpoch1(.control(.bye(seq: 99, reason: "revoked")))
        keptCallbackFromEpoch1(.control(.health(seq: 99, ack: 99, rx: 0, selected: false, output: false)))
        keptCallbackFromEpoch1(.transport(iceConnected: false, dtlsConnected: false, selected: nil))
        keptCallbackFromEpoch1(.prepared(.failure(.internalError)))
        keptCallbackFromEpoch1(.applied(.failure(.internalError)))
        try? await Task.sleep(for: .milliseconds(50))

        // Epoch 2 link B must remain completely unaffected!
        let snapAfter = runner.currentSnapshot()
        XCTAssertTrue(snapAfter.machine.isConnected)
        XCTAssertEqual(snapAfter.machine.state.active?.id, linkBID)
        XCTAssertEqual(snapAfter.machine.state.violations, 0)
        XCTAssertTrue(linkB.closedReasons.isEmpty)
        XCTAssertEqual(linkB.gateHistory.last, true)
    }

    #if DEBUG
    func testDebugControlEchoPingPongPreservesMachineSequenceNumbers() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 1_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let link = try XCTUnwrap(rtcFactory.link(for: linkID))

        link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        link.emit(.channelOpen)
        _ = await waitUntil { !link.sentControls.isEmpty }
        clock.advance(by: 50)
        link.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let connected = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(connected)

        // Start a 3-ping control echo task while echoing every outbound `.ping` as `.pong`.
        let echoTask = Task {
            await runner.measureDebugControlEchoRTT(count: 3, intervalMs: 10, timeoutMs: 10_000)
        }
        var repliedPings = Set<UInt64>()
        var pongSeq: UInt64 = 2
        let deadline = Date().addingTimeInterval(15.0)
        while repliedPings.count < 3 && Date() < deadline {
            for ctrl in link.sentControls {
                if case let .ping(seq, ns) = ctrl, !repliedPings.contains(seq) {
                    repliedPings.insert(seq)
                    link.emit(.control(.pong(seq: pongSeq, ns: ns)))
                    pongSeq += 1
                }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }

        let samples = await echoTask.value
        XCTAssertEqual(samples.count, 3, "All 3 timestamped control echo pings must resolve")
        // Real DebugHostClock RTT bound: strict 500 ms locally, widened on SKYMIC_SLOW_MACHINE=1
        // where 3-vCPU runner pauses can delay the test echo loop or runnerQueue.
        let maxRttMs = Self.isSlowMachine ? 5_000.0 : 500.0
        for rtt in samples {
            XCTAssertGreaterThanOrEqual(rtt, 0.0)
            XCTAssertLessThan(rtt, maxRttMs)
        }

        // Subsequent SenderMachine `.state` (mute toggle) must carry a strictly higher wire seq than all pings!
        let maxPingSeq = repliedPings.max() ?? 0
        runner.sendSync(.mute(true))
        let stateSentAfterPing = await waitUntil {
            link.sentControls.contains { ctrl in
                if case let .state(seq, _, _, muted, _) = ctrl {
                    return muted && seq > maxPingSeq
                }
                return false
            }
        }
        XCTAssertTrue(stateSentAfterPing, "Subsequent SenderMachine .state must carry strictly increasing wire seq after DEBUG pings")
    }
    #endif

    func testPlainCopyForbidsMediaTrafficICEAndSDP() {
        let forbidden = ["media traffic", "ice", "sdp"]
        var texts: [String] = []
        for entry in SenderStateCatalog.allSenderStates {
            let m = entry.model
            texts.append(m.primaryStatusTitle)
            texts.append(m.primaryStatusBadge)
            texts.append(m.primaryStatusSubtitle)
            if let banner = m.guidanceBanner {
                texts.append(banner.title)
                texts.append(banner.message)
            }
        }
        for entry in SenderStateCatalog.allPairingStates {
            if case .result(let r) = entry.model.step {
                texts.append(r.title)
                texts.append(r.message)
            }
        }
        for text in texts {
            let lower = text.lowercased()
            for term in forbidden {
                let pattern = term.contains(" ") ? term : "\\b\(term)\\b"
                XCTAssertNil(
                    lower.range(of: pattern, options: .regularExpression),
                    "Forbidden technical term '\(term)' appeared in UI text: \(text)"
                )
            }
        }
    }

    @MainActor
    func testCaptureDiagnosticsDismissalAndStopRemainResponsiveWhenCaptureBackendIsSuspended() async throws {
        // Suspended capture diagnostics source whose backend queue stays blocked during refresh,
        // dismissal (`detach()`), and sender `Stop`.
        final class SuspendedDiagnosticsSource: CaptureDiagnosticsReadingSource, @unchecked Sendable {
            private let lock = NSLock()
            private var pendingCompletions: [@Sendable (CaptureLiveDiagnosticsReading) -> Void] = []
            private(set) var readRequests = 0
            private(set) var callbackUpdates = 0

            func readDiagnosticsAsync(_ completion: @escaping @Sendable (CaptureLiveDiagnosticsReading) -> Void) {
                lock.withLock {
                    readRequests += 1
                    pendingCompletions.append(completion)
                }
            }

            func setDiagnosticsCallbacksAsync(
                onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)?,
                onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)?
            ) {
                lock.withLock { callbackUpdates += 1 }
            }

            var requestCount: Int { lock.withLock { readRequests } }
            var callbackUpdateCount: Int { lock.withLock { callbackUpdates } }

            func completeAll(with reading: CaptureLiveDiagnosticsReading) {
                let completions = lock.withLock { () -> [@Sendable (CaptureLiveDiagnosticsReading) -> Void] in
                    let list = pendingCompletions
                    pendingCompletions.removeAll()
                    return list
                }
                for c in completions {
                    c(reading)
                }
            }
        }

        let baselineCapture = MicrophoneCapture()
        let baselineReading: CaptureLiveDiagnosticsReading = await withCheckedContinuation { cont in
            baselineCapture.readDiagnosticsAsync { reading in
                cont.resume(returning: reading)
            }
        }

        let suspendedSource = SuspendedDiagnosticsSource()
        let observer = LinkedCaptureDiagnosticsObserver(capture: suspendedSource)

        // Start a real SenderEffectRunner alongside the suspended diagnostics source.
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 1_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }
        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        XCTAssertTrue(runner.currentSnapshot().machine.state.wanted)

        // Burst refresh requests while backend is completely suspended: MainActor MUST return immediately
        // and coalesce multiple refreshes into at most 1 in-flight request!
        // Non-blocking is structurally guaranteed because `suspendedSource.completeAll` has not been called;
        // wall-clock responsiveness limit stays strict 50 ms locally and widens on SKYMIC_SLOW_MACHINE=1.
        let maxResponsivenessMs = Self.isSlowMachine ? 5_000.0 : 50.0
        let t0 = DispatchTime.now().uptimeNanoseconds
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: false)
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: true)
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: false)
        _ = observer.isSessionActive
        _ = observer.statusText
        _ = observer.formattedLevelDBFS
        let refreshElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(refreshElapsedMs, maxResponsivenessMs, "Opening/refreshing diagnostics must never block MainActor behind suspended capture backend")
        XCTAssertEqual(suspendedSource.requestCount, 1, "In-flight async read must coalesce bursts")

        // Dismiss diagnostics AND tap Stop while backend is STILL suspended: BOTH must remain responsive!
        let t1 = DispatchTime.now().uptimeNanoseconds
        observer.detach()
        runner.send(.stop)
        let actionElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1_000_000.0
        XCTAssertLessThan(actionElapsedMs, maxResponsivenessMs, "Dismissing diagnostics and sending Stop must remain responsive while capture backend is suspended")

        let stopped = await waitUntil { !runner.currentSnapshot().machine.state.wanted && capture.stopCount == 1 }
        XCTAssertTrue(stopped, "Sender Stop must complete while diagnostics backend is suspended")

        // Releasing suspended readings after detach must safely ignore stale deliveries.
        suspendedSource.completeAll(with: baselineReading)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(observer.lastAppliedGeneration, 0, "Detached observer must not apply late deliveries")

        // Verify live async delivery through the coalescer when NOT detached.
        let liveSource = SuspendedDiagnosticsSource()
        let liveObserver = LinkedCaptureDiagnosticsObserver(capture: liveSource)
        liveObserver.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: false)
        liveSource.completeAll(with: baselineReading)
        let delivered = await waitUntilMain { liveObserver.lastAppliedGeneration >= 1 }
        XCTAssertTrue(delivered, "Live observer must asynchronously apply reading through coalescer")
        liveObserver.detach()
    }

    @MainActor
    func testRapidMuteTogglesWhileSnapshotDeliveryIsSuspendedReturnToOriginalState() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 1_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        // Gate snapshot delivery behind a suspended queue so UI snapshot stays stale during rapid taps.
        let snapshotGate = OSAllocatedUnfairLock<(suspended: Bool, held: [SenderRunnerSnapshot])>(initialState: (false, []))
        var appliedSnapshots: [SenderRunnerSnapshot] = []
        let coalescer = LatestSnapshotCoalescer<SenderRunnerSnapshot> { snap in
            appliedSnapshots.append(snap)
        }
        defer { coalescer.stop() }
        runner.setObserver { snap in
            let deliverNow = snapshotGate.withLock { s -> Bool in
                if s.suspended {
                    s.held.append(snap)
                    return false
                }
                return true
            }
            if deliverNow {
                coalescer.publish(generation: snap.generation, snapshot: snap)
            }
        }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        runner.sendSync(.mute(true))
        let reachedMuted = await waitUntilMain { appliedSnapshots.last?.machine.state.muted == true }
        XCTAssertTrue(reachedMuted)
        XCTAssertTrue(capture.muted)

        // Seed mute history at the starting muted=true state before the two rapid toggles.
        capture.resetMuteHistory(seedCurrent: true)
        #if DEBUG
        runner.resetDebugCaptureMuteHistory(seedCurrent: true)
        XCTAssertEqual(runner.debugCaptureMuteHistorySnapshot(), [true])
        #endif

        // Suspend snapshot delivery: MainActor snapshot remains frozen at muted == true.
        snapshotGate.withLock { $0.suspended = true }
        let appliedCountBeforeTaps = appliedSnapshots.count

        // Two rapid explicit mute commands while snapshot delivery is suspended (true -> false -> true).
        runner.setMute(false)
        runner.setMute(true)

        let runnerSettled = await waitUntil {
            // Runner has processed both toggles and returned to muted == true.
            runner.currentSnapshot().machine.state.muted == true
                && snapshotGate.withLock { $0.held.count >= 2 }
        }
        XCTAssertTrue(runnerSettled)
        XCTAssertEqual(appliedSnapshots.count, appliedCountBeforeTaps, "Snapshots must still be suspended")
        XCTAssertTrue(runner.currentSnapshot().machine.state.muted, "Two rapid toggles from muted must return to muted")
        XCTAssertTrue(capture.muted, "Capture mute state must match returned muted state")
        // Prove the exact ordered capture mute transitions `true -> false -> true` (never two ignored toggles).
        XCTAssertEqual(capture.muteHistory, [true, false, true], "Expected exact ordered capture mute transitions true -> false -> true")
        let heldMutedSequence = snapshotGate.withLock { $0.held.map(\.machine.state.muted) }
        XCTAssertEqual(heldMutedSequence, [false, true], "Expected ordered snapshot transitions false -> true during rapid double-tap")
        #if DEBUG
        XCTAssertEqual(
            runner.debugCaptureMuteHistorySnapshot(),
            [true, false, true],
            "Runner debug mute history must record exact ordered capture transitions true -> false -> true"
        )
        // Prove a seeded history with no toggles cannot pass as `[true, false, true]`.
        runner.resetDebugCaptureMuteHistory(seedCurrent: true)
        XCTAssertEqual(runner.debugCaptureMuteHistorySnapshot(), [true])
        #endif

        // Resume snapshot delivery and confirm coalesced UI catches up cleanly to muted == true.
        let held = snapshotGate.withLock { s -> [SenderRunnerSnapshot] in
            s.suspended = false
            let list = s.held
            s.held.removeAll()
            return list
        }
        for snap in held {
            coalescer.publish(generation: snap.generation, snapshot: snap)
        }
        let uiCaughtUp = await waitUntilMain { appliedSnapshots.count > appliedCountBeforeTaps }
        XCTAssertTrue(uiCaughtUp)
        XCTAssertEqual(appliedSnapshots.last?.machine.state.muted, true)
    }

    // MARK: - Credential & Lifecycle Tests

    /// Controllable wrapper around `InMemoryPairingStore` that can inject load/write failures on demand.
    private final class FaultInjectablePairingStore: PairingStore, @unchecked Sendable {
        private let inner = InMemoryPairingStore()
        private let lock = NSLock()
        var failLoads = false
        var failRemoves = false

        func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
            if lock.withLock({ failLoads }) {
                throw PairingStoreError.storageFailure("injected read failure")
            }
            return try inner.load()
        }

        func stage(_ record: PeerRecord, expires: Date) throws {
            try inner.stage(record, expires: expires)
        }

        func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord {
            try inner.promote(pendingRevision: pendingRevision, now: now)
        }

        func replaceLocal(_ record: PeerRecord) throws {
            try inner.replaceLocal(record)
        }

        @discardableResult
        func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult {
            if lock.withLock({ failRemoves }) {
                throw PairingStoreError.storageFailure("injected write failure")
            }
            return try inner.remove(revision: revision, clearPending: clearPending)
        }

        func setFailLoads(_ fail: Bool) {
            lock.withLock { failLoads = fail }
        }
    }

    @MainActor
    func testPairingReplaceLocalHaltsActiveSessionSynchronouslyBeforePairDoneIsSent() async throws {
        let store = InMemoryPairingStore()
        let peerA = makePeer()
        let peerBID = DeviceID(bytes: Array(UInt8(0x51)...UInt8(0x60)))!
        let peerB = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B",
            key: Data(repeating: 0xEF, count: 32),
            endpoint: "100.64.10.3:47611"
        )!
        try store.replaceLocal(peerA)

        let clock = FakeSenderClock(startMs: 5_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: signaling,
            onPairingModelChanged: { _ in },
            onPeerUpdated: { _, _ in },
            onDismissRequested: {},
            metadataRetryBaseDelayMs: 30
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedA = await waitUntilMain { controller.currentPeer?.revision == peerA.revision }
        XCTAssertTrue(loadedA)

        // Start active link to Peer A and verify gate open + capture running.
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peerA.id, revision: peerA.revision))
        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkAID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        clock.advance(by: 50)
        linkA.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let sendingA = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(sendingA)
        XCTAssertEqual(linkA.gateHistory.last, true)
        XCTAssertEqual(capture.stopCount, 0)

        // Pair with B: write replaceLocal(peerB) and suspend BEFORE PairDone is sent!
        let replaceFinished = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releasePairDone = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let pairBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.3", index: 11)
        signaling.pairHandler = { _, _, coordinatedStore, _ in
            try? coordinatedStore.replaceLocal(peerB)
            replaceFinished.withLock { $0 = true }
            await withCheckedContinuation { cont in
                releasePairDone.withLock { $0 = cont }
            }
            return .completed(revision: peerB.revision, boundary: pairBoundary)
        }

        controller.openPairing()
        controller.submitEntry(address: "100.64.10.3:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }

        let didReplace = await waitUntil { replaceFinished.withLock { $0 } }
        XCTAssertTrue(didReplace)

        // STRICTLY BEFORE PairDone is sent/resumed, link A's gate MUST be closed,
        // capture MUST be stopped, and machine MUST already hold peerB.revision!
        let snapBeforePairDone = runner.currentSnapshot()
        XCTAssertFalse(snapBeforePairDone.machine.state.wanted, "Session to A must halt before PairDone is sent")
        XCTAssertEqual(snapBeforePairDone.machine.state.revision, peerB.revision)
        XCTAssertEqual(snapBeforePairDone.machine.terminalReason, .credentialChanged)
        XCTAssertEqual(linkA.gateHistory.last, false, "Link A audio gate must be closed before PairDone")
        XCTAssertEqual(capture.stopCount, 1, "Capture unit must be stopped before PairDone")
        let linkAClosedBeforePairDone = await waitUntil { !linkA.closedReasons.isEmpty }
        XCTAssertTrue(linkAClosedBeforePairDone, "Link A must close on teardownQueue before PairDone resumes")

        // Resume PairDone and confirm UI updates to peerB.
        releasePairDone.withLock { c -> CheckedContinuation<Void, Never>? in let v = c; c = nil; return v }?.resume()
        let updatedToB = await waitUntilMain { controller.currentPeer?.revision == peerB.revision }
        XCTAssertTrue(updatedToB)
    }

    @MainActor
    func testFailedReloadAfterReplacementKeepsGateClosedAndNeverResurrectsObsoleteRevision() async throws {
        let store = FaultInjectablePairingStore()
        let peerA = makePeer()
        let peerBID = DeviceID(bytes: Array(UInt8(0x61)...UInt8(0x70)))!
        let peerB = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B",
            key: Data(repeating: 0xAA, count: 32),
            endpoint: "100.64.10.4:47611"
        )!
        try store.replaceLocal(peerA)

        let clock = FakeSenderClock(startMs: 5_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: signaling,
            onPairingModelChanged: { _ in },
            onPeerUpdated: { _, _ in },
            onDismissRequested: {},
            metadataRetryBaseDelayMs: 30
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedA = await waitUntilMain { controller.currentPeer?.revision == peerA.revision }
        XCTAssertTrue(loadedA)

        // Start sending to Peer A.
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peerA.id, revision: peerA.revision))
        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkAID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        clock.advance(by: 50)
        linkA.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let sendingA = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(sendingA)

        // Part A: replaceLocal(peerB) succeeds, then load() fails during reconcileCommitted!
        let pairBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.4", index: 11)
        signaling.pairHandler = { _, _, coordinatedStore, _ in
            try? coordinatedStore.replaceLocal(peerB)
            store.setFailLoads(true)
            return .completed(revision: peerB.revision, boundary: pairBoundary)
        }

        controller.openPairing()
        controller.submitEntry(address: "100.64.10.4:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }

        let settled = await waitUntilMain {
            controller.pairingModel.step == .result(
                .pairedMetadataUnavailable(endpoint: "100.64.10.4:47611", pendingMacConfirmation: false)
            )
        }
        XCTAssertTrue(settled)
        // Gate & capture MUST remain closed, machine holds peerB.revision, stale peerA cleared from UI!
        XCTAssertFalse(runner.currentSnapshot().machine.state.wanted)
        XCTAssertEqual(runner.currentSnapshot().machine.state.revision, peerB.revision)
        XCTAssertEqual(linkA.gateHistory.last, false)
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertNil(controller.currentPeer, "Must clear obsolete peerA when authoritative revision changed and reload failed")

        // Recover metadata via retryMetadataRefresh once store reads work again.
        store.setFailLoads(false)
        controller.retryMetadataRefresh()
        let recoveredB = await waitUntilMain { controller.currentPeer?.revision == peerB.revision }
        XCTAssertTrue(recoveredB)

        // Part B: An earlier pairing's reconcileCommitted(expectedRevision: peerB.revision)
        // running AFTER a newer removal (authoritative revision == nil) with a failing load() MUST NEVER
        // resurrect obsolete peerB.revision in SenderMachine!
        let removeRes = await coord.remove(revision: peerB.revision)
        if case .removed(_, let activeRev, _) = removeRes {
            XCTAssertNil(activeRev)
        } else {
            XCTFail("Expected .removed")
        }
        XCTAssertNil(runner.currentSnapshot().machine.state.revision)

        store.setFailLoads(true)
        let lateReconcile = await coord.reconcileCommitted(expectedRevision: peerB.revision)
        if case .metadataRefreshFailed(_, let authRev, _) = lateReconcile {
            XCTAssertNil(authRev)
        } else {
            XCTFail("Expected .metadataRefreshFailed with nil authoritative revision")
        }
        XCTAssertNil(
            runner.currentSnapshot().machine.state.revision,
            "Failed reload in obsolete reconcileCommitted must NEVER resurrect obsolete expectedRevision"
        )
    }

    @MainActor
    func testCommittedReplacementWithFailedReadDoesNotClaimPreviousPairingKeptAndRecoversAutomatically() async throws {
        let store = FaultInjectablePairingStore()
        let peerA = makePeer()
        let peerBID = DeviceID(bytes: Array(UInt8(0x63)...UInt8(0x72)))!
        let peerB = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: "100.64.10.6:47611"
        )!
        try store.replaceLocal(peerA)

        let clock = FakeSenderClock(startMs: 5_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: signaling,
            onPairingModelChanged: { _ in },
            onPeerUpdated: { _, _ in },
            onDismissRequested: {},
            metadataRetryBaseDelayMs: 30
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedA = await waitUntilMain { controller.currentPeer?.revision == peerA.revision }
        XCTAssertTrue(loadedA)

        // Start sending to A.
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peerA.id, revision: peerA.revision))
        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkAID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        clock.advance(by: 50)
        linkA.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let sendingA = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(sendingA)

        // Replacement B commits locally, then follow-up Keychain load fails!
        let pairBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.6", index: 11)
        signaling.pairHandler = { _, _, coordinatedStore, _ in
            try? coordinatedStore.replaceLocal(peerB)
            store.setFailLoads(true)
            return .completed(revision: peerB.revision, boundary: pairBoundary)
        }

        controller.openPairing()
        controller.submitEntry(address: "100.64.10.6:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }

        let reachedResult = await waitUntilMain {
            if case .result = controller.pairingModel.step { return true }
            return false
        }
        XCTAssertTrue(reachedResult)

        // Must NOT report .storageFailed ("Your previous pairing was kept") after B committed!
        if case .result(let res) = controller.pairingModel.step {
            XCTAssertNotEqual(res, .storageFailed, "Committed replacement must not report storageFailed")
            XCTAssertFalse(
                res.message.localizedCaseInsensitiveContains("previous pairing was kept"),
                "Must not falsely claim previous pairing was kept after B committed: \(res.message)"
            )
        } else {
            XCTFail("Expected .result step")
        }

        // Once Keychain reads recover, controller MUST automatically recover peerB without manual test calls!
        store.setFailLoads(false)
        let autoRecoveredB = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.currentPeer?.revision == peerB.revision
        }
        XCTAssertTrue(autoRecoveredB, "Controller must automatically recover peerB metadata once Keychain reads succeed")

        // Open sheet must transition to .paired(macName: "Mac-B", ...) automatically once recovered!
        let sheetUpdatedToPaired = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.pairingModel.step == .result(.paired(macName: "Mac-B", endpoint: "100.64.10.6:47611"))
        }
        XCTAssertTrue(sheetUpdatedToPaired, "Open pairing sheet must transition to .paired once metadata recovers")
    }

    @MainActor
    func testLaunchReadFailureRecoversAutomaticallyWhenKeychainBecomesReadable() async throws {
        let store = FaultInjectablePairingStore()
        let peerA = makePeer()
        try store.replaceLocal(peerA)
        store.setFailLoads(true)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: FakeSenderCapture(isSimulatorToneEnabled: true),
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 5_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: FakeSenderSignaling(boundary: boundary),
            onPairingModelChanged: { _ in },
            onPeerUpdated: { _, _ in },
            onDismissRequested: {},
            metadataRetryBaseDelayMs: 30
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let sawStoreError = await waitUntil { runner.currentSnapshot().storeErrorMessage != nil }
        XCTAssertTrue(sawStoreError)
        XCTAssertNil(controller.currentPeer)
        XCTAssertNil(runner.currentSnapshot().machine.state.revision)

        // Keychain becomes readable: automatic retry must recover BOTH currentPeer and machine revision!
        store.setFailLoads(false)
        let recovered = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.currentPeer?.revision == peerA.revision
                && runner.currentSnapshot().machine.state.revision == peerA.revision
        }
        XCTAssertTrue(recovered, "Launch Keychain read failure must recover automatically once Keychain is readable")
        XCTAssertFalse(controller.needsMetadataRecovery)
    }

    @MainActor
    func testVisibleRetryActionRestoresStartAndWriteFailureReservesPreviousPairingKeptCopy() async throws {
        let store = FaultInjectablePairingStore()
        let peerA = makePeer()
        let peerBID = DeviceID(bytes: Array(UInt8(0x64)...UInt8(0x73)))!
        let peerB = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B-Retry",
            key: Data(repeating: 0xBC, count: 32),
            endpoint: "100.64.10.7:47611"
        )!
        try store.replaceLocal(peerA)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: FakeSenderCapture(isSimulatorToneEnabled: true),
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 5_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        let signaling = FakeSenderSignaling(boundary: boundary)
        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )
        // Use a long auto-retry interval (30 s) so recovery MUST happen through the visible Retry action!
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: signaling,
            onPairingModelChanged: { _ in },
            onPeerUpdated: { _, _ in },
            onDismissRequested: {},
            onMetadataRecovered: { [weak runner] in runner?.dismissStoreError() },
            metadataRetryBaseDelayMs: 30_000
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedA = await waitUntilMain { controller.currentPeer?.revision == peerA.revision }
        XCTAssertTrue(loadedA)

        // 1. Failed write reserves .storageFailed ("Your previous pairing was kept.") and keeps peerA usable.
        signaling.pairHandler = { _, _, _, _ in
            return .failed(.storageFailed)
        }
        controller.openPairing()
        controller.submitEntry(address: "100.64.10.7:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }
        let writeFailed = await waitUntilMain { controller.pairingModel.step == .result(.storageFailed) }
        XCTAssertTrue(writeFailed)
        XCTAssertTrue(PairingResult.storageFailed.message.contains("Your previous pairing was kept."))
        XCTAssertEqual(controller.currentPeer?.revision, peerA.revision)

        // 2. Committed unconfirmed-PairDone replacement with failed metadata read -> distinct .pairedMetadataUnavailable!
        let pairBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.7", index: 11)
        signaling.pairHandler = { _, _, coordinatedStore, _ in
            try? coordinatedStore.replaceLocal(peerB)
            store.setFailLoads(true)
            return .completedUnconfirmedPairDone(revision: peerB.revision, boundary: pairBoundary, deliveryFailure: .timeout)
        }
        controller.editDestination()
        controller.submitEntry(address: "100.64.10.7:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }
        let expectedMetaUnavail = PairingResult.pairedMetadataUnavailable(
            endpoint: "100.64.10.7:47611",
            pendingMacConfirmation: true
        )
        let gotMetaUnavail = await waitUntilMain { controller.pairingModel.step == .result(expectedMetaUnavail) }
        XCTAssertTrue(gotMetaUnavail)
        XCTAssertTrue(expectedMetaUnavail.needsMetadataRetry)
        XCTAssertEqual(controller.pairingModel.step.caseName, "result_metadata_unavailable")
        XCTAssertTrue(controller.needsMetadataRecovery)
        XCTAssertNil(controller.currentPeer)

        // Main screen model while metadata is unavailable must show Retry banner, NOT "Could Not Save Pairing Change"!
        let unavailableModel = iPadSenderModel.from(
            machineState: runner.currentSnapshot().machine.state,
            pairedMac: nil,
            inputLevelDBFS: nil,
            networkQuality: .empty,
            settings: CaptureSettings(),
            nowMs: 5_100,
            storeErrorMessage: runner.currentSnapshot().storeErrorMessage,
            credentialMetadataUnavailable: controller.needsMetadataRecovery
        )
        XCTAssertFalse(unavailableModel.canStart)
        XCTAssertEqual(unavailableModel.guidanceBanner?.action, .retryCredentialLoad)
        XCTAssertFalse(unavailableModel.guidanceBanner?.message.contains("was not changed") ?? true)

        // Invoke production Retry action once Keychain is readable: must reload metadata (NOT return to .entry)
        // and restore Start + transition open sheet to .pairedPendingMacConfirmation!
        store.setFailLoads(false)
        controller.retryMetadataRefresh()
        let recoveredSheet = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.currentPeer?.revision == peerB.revision
                && controller.pendingMacConfirmation == true
                && controller.pairingModel.step == .result(
                    .pairedPendingMacConfirmation(macName: "Mac-B-Retry", endpoint: "100.64.10.7:47611")
                )
        }
        XCTAssertTrue(recoveredSheet)
        XCTAssertFalse(controller.needsMetadataRecovery)
        let recoveredModel = iPadSenderModel.from(
            machineState: runner.currentSnapshot().machine.state,
            pairedMac: controller.currentPeer.map {
                PairedMacSummary(revision: $0.revision, name: $0.name, endpoint: $0.endpoint ?? "", pendingMacConfirmation: controller.pendingMacConfirmation)
            },
            inputLevelDBFS: nil,
            networkQuality: .empty,
            settings: CaptureSettings(),
            nowMs: 5_200,
            storeErrorMessage: runner.currentSnapshot().storeErrorMessage,
            credentialMetadataUnavailable: controller.needsMetadataRecovery
        )
        XCTAssertTrue(recoveredModel.canStart, "Start must be usable again once peerB metadata recovers")

        // 3. Stale removal when currentPeer was cleared and follow-up reload fails must recover via foreground wake!
        let peerCID = DeviceID(bytes: Array(UInt8(0x65)...UInt8(0x74)))!
        let peerC = PeerRecord(
            id: peerCID,
            revision: UUID(),
            name: "Mac-C-Wake",
            key: Data(repeating: 0xCD, count: 32),
            endpoint: "100.64.10.8:47611"
        )!
        try coord.coordinatedStore.replaceLocal(peerC)
        store.setFailLoads(true)
        controller.removePairedMac(revision: peerA.revision)
        let clearedDeadPeer = await waitUntilMain { controller.currentPeer == nil && controller.needsMetadataRecovery }
        XCTAssertTrue(clearedDeadPeer, "Mismatched peerB must be cleared when authoritative revision is peerC and reload fails")

        // Foreground wake (retryMetadataRefreshIfNeeded) once Keychain is readable restores peerC!
        store.setFailLoads(false)
        controller.retryMetadataRefreshIfNeeded()
        let recoveredC = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.currentPeer?.revision == peerC.revision && !controller.needsMetadataRecovery
        }
        XCTAssertTrue(recoveredC, "Foreground wake retry must recover surviving peerC after failed metadata read")
    }

    /// Closing or swiping away the pairing sheet BEFORE Keychain metadata
    /// recovery must preserve pending Mac confirmation keyed by committed revision, so once automatic
    /// recovery restores Start the main screen STILL displays the Mac confirmation warning.
    @MainActor
    func testClosingSheetBeforeMetadataRecoveryPreservesPendingMacConfirmation() async throws {
        let store = FaultInjectablePairingStore()
        let peerA = makePeer()
        let peerBID = DeviceID(bytes: Array(UInt8(0x66)...UInt8(0x75)))!
        let peerB = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B-Dismissed",
            key: Data(repeating: 0xCE, count: 32),
            endpoint: "100.64.10.66:47611"
        )!
        let peerCID = DeviceID(bytes: Array(UInt8(0x67)...UInt8(0x76)))!
        let peerC = PeerRecord(
            id: peerCID,
            revision: UUID(),
            name: "Mac-C-Confirmed",
            key: Data(repeating: 0xCF, count: 32),
            endpoint: "100.64.10.67:47611"
        )!
        try store.replaceLocal(peerA)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: FakeSenderCapture(isSimulatorToneEnabled: true),
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 6_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        let signaling = FakeSenderSignaling(boundary: boundary)
        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )
        var latestPublished: (peer: PeerRecord?, pending: Bool) = (nil, false)
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: signaling,
            onPairingModelChanged: { _ in },
            onPeerUpdated: { peer, pending in
                latestPublished = (peer, pending)
            },
            onDismissRequested: {},
            onMetadataRecovered: { [weak runner] in runner?.dismissStoreError() },
            metadataRetryBaseDelayMs: 30
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedA = await waitUntilMain { controller.currentPeer?.revision == peerA.revision }
        XCTAssertTrue(loadedA)

        // 1. PairDone delivery fails AND subsequent Keychain read fails transiently.
        let pairBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.66", index: 11)
        signaling.pairHandler = { _, _, coordinatedStore, _ in
            try? coordinatedStore.replaceLocal(peerB)
            store.setFailLoads(true)
            return .completedUnconfirmedPairDone(revision: peerB.revision, boundary: pairBoundary, deliveryFailure: .timeout)
        }
        controller.openPairing()
        controller.submitEntry(address: "100.64.10.66:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }
        let expectedUnavail = PairingResult.pairedMetadataUnavailable(
            endpoint: "100.64.10.66:47611",
            pendingMacConfirmation: true
        )
        let gotUnavail = await waitUntilMain { controller.pairingModel.step == .result(expectedUnavail) }
        XCTAssertTrue(gotUnavail)
        XCTAssertTrue(controller.needsMetadataRecovery)
        XCTAssertNil(controller.currentPeer)

        // 2. User closes the pairing sheet BEFORE metadata recovery succeeds!
        //    Also let an additional transient Keychain failure happen while closed.
        controller.closePairing()
        controller.retryMetadataRefresh()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(controller.needsMetadataRecovery)
        XCTAssertNil(controller.currentPeer)

        // 3. Keychain becomes readable: automatic retry restores Start AND preserves the
        //    pending Mac confirmation warning keyed by peerB.revision!
        store.setFailLoads(false)
        let autoRecovered = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.currentPeer?.revision == peerB.revision && !controller.needsMetadataRecovery
        }
        XCTAssertTrue(autoRecovered, "Automatic metadata recovery must restore peerB after sheet dismissal")
        XCTAssertTrue(
            controller.pendingMacConfirmation,
            "Pending Mac confirmation MUST survive sheet dismissal before metadata recovery"
        )
        XCTAssertEqual(latestPublished.peer?.revision, peerB.revision)
        XCTAssertTrue(latestPublished.pending)

        let mainModel = iPadSenderModel.from(
            machineState: runner.currentSnapshot().machine.state,
            pairedMac: latestPublished.peer.map {
                PairedMacSummary(
                    revision: $0.revision,
                    name: $0.name,
                    endpoint: $0.endpoint ?? "",
                    pendingMacConfirmation: latestPublished.pending
                )
            },
            inputLevelDBFS: nil,
            networkQuality: .empty,
            settings: CaptureSettings(),
            nowMs: 6_200,
            storeErrorMessage: runner.currentSnapshot().storeErrorMessage,
            credentialMetadataUnavailable: controller.needsMetadataRecovery
        )
        XCTAssertTrue(mainModel.canStart, "Start must be usable once peerB metadata recovers")
        XCTAssertEqual(mainModel.pairedMac?.pendingMacConfirmation, true)
        XCTAssertEqual(mainModel.guidanceBanner?.action, .pairAgain)
        XCTAssertTrue(mainModel.guidanceBanner?.message.contains("Keep the app open on your Mac") ?? false)
        XCTAssertTrue(mainModel.guidanceBanner?.message.contains("Pair Device on your Mac") ?? false)

        // 4. Stale connection snapshot from superseded peerA MUST NOT clear peerB's warning;
        //    only connecting under peerB.revision clears it!
        controller.clearPendingMacConfirmationIfConnected(revision: peerA.revision)
        XCTAssertTrue(controller.pendingMacConfirmation, "Old peerA revision must not clear peerB confirmation warning")
        controller.clearPendingMacConfirmationIfConnected(revision: peerB.revision)
        XCTAssertFalse(controller.pendingMacConfirmation, "Connecting under peerB revision must clear confirmation warning")
        XCTAssertFalse(latestPublished.pending)

        // 5. Swipe-dismissal WHILE unconfirmed PairDone is still in flight + failed Keychain read
        //    must ALSO preserve pending Mac confirmation until metadata recovers, and superseding
        //    with a confirmed peerC must clear it cleanly.
        let peerB2 = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B2-Swiped",
            key: Data(repeating: 0xCA, count: 32),
            endpoint: "100.64.10.66:47611"
        )!
        let releasePairDone = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let committedSignal = OSAllocatedUnfairLock<Bool>(initialState: false)
        signaling.pairHandler = { _, _, coordinatedStore, _ in
            try? coordinatedStore.replaceLocal(peerB2)
            store.setFailLoads(true)
            committedSignal.withLock { $0 = true }
            await withCheckedContinuation { cont in
                releasePairDone.withLock { $0 = cont }
            }
            return .completedUnconfirmedPairDone(revision: peerB2.revision, boundary: pairBoundary, deliveryFailure: .cancelled)
        }
        controller.openPairing()
        controller.submitEntry(address: "100.64.10.66:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }
        let committedB2 = await waitUntil { committedSignal.withLock { $0 } }
        XCTAssertTrue(committedB2)
        // Dismiss sheet interactively BEFORE PairDone / reconcileCommitted even completes!
        controller.handleSheetDismissed()
        releasePairDone.withLock { c -> CheckedContinuation<Void, Never>? in let v = c; c = nil; return v }?.resume()

        let recoveringB2 = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.needsMetadataRecovery && controller.currentPeer == nil
        }
        XCTAssertTrue(recoveringB2)

        store.setFailLoads(false)
        let recoveredB2 = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.currentPeer?.revision == peerB2.revision && !controller.needsMetadataRecovery
        }
        XCTAssertTrue(recoveredB2)
        XCTAssertTrue(controller.pendingMacConfirmation, "Warning must survive swipe dismissal before reconcileCommitted")

        // Superseding peerB2 with confirmed peerC clears pendingMacConfirmation cleanly.
        signaling.pairHandler = { _, _, coordinatedStore, _ in
            try? coordinatedStore.replaceLocal(peerC)
            return .completed(revision: peerC.revision, boundary: pairBoundary)
        }
        controller.openPairing()
        controller.submitEntry(address: "100.64.10.67:47611", code: "2345-6789-ABCD")
        if case .confirmingDestination(let ep, _) = controller.pairingModel.step {
            controller.confirmDestination(ep)
        } else {
            XCTFail("Expected confirmingDestination")
        }
        let confirmedC = await waitUntilMain(timeoutSeconds: 15.0) {
            controller.currentPeer?.revision == peerC.revision
        }
        XCTAssertTrue(confirmedC)
        XCTAssertFalse(controller.pendingMacConfirmation, "Confirmed peerC must clear earlier peerB2 warning")
    }

    @MainActor
    func testStaleRemovalWithFailingMetadataRefreshPreservesSurvivingCurrentPeer() async throws {
        let store = FaultInjectablePairingStore()
        let peerA = makePeer()
        let peerBID = DeviceID(bytes: Array(UInt8(0x71)...UInt8(0x80)))!
        let peerB = PeerRecord(
            id: peerBID,
            revision: UUID(),
            name: "Mac-B",
            key: Data(repeating: 0xCC, count: 32),
            endpoint: "100.64.10.5:47611"
        )!
        try store.replaceLocal(peerB)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: FakeSenderCapture(isSimulatorToneEnabled: true),
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 5_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        let coord = iPadCredentialCoordinator(
            store: store,
            onCredentialChanged: { [weak runner] rev in runner?.sendSync(.credential(active: rev)) },
            onStoreFailed: { [weak runner] msg in runner?.send(.storeFailed(msg)) }
        )
        var peerUpdates = 0
        let controller = iPadPairingController(
            localID: localID,
            localName: "iPad",
            credentialCoordinator: coord,
            signalingDriver: FakeSenderSignaling(boundary: boundary),
            onPairingModelChanged: { _ in },
            onPeerUpdated: { _, _ in peerUpdates += 1 },
            onDismissRequested: {}
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let loadedB = await waitUntilMain { controller.currentPeer?.revision == peerB.revision }
        XCTAssertTrue(loadedB)
        XCTAssertEqual(runner.currentSnapshot().machine.state.revision, peerB.revision)

        // Inject follow-up load() failure and execute a STALE remove of obsolete peerA!
        store.setFailLoads(true)
        let updatesBefore = peerUpdates
        controller.removePairedMac(revision: peerA.revision)
        let updated = await waitUntilMain { peerUpdates > updatesBefore }
        XCTAssertTrue(updated)

        // Surviving peerB MUST remain intact in BOTH machine AND controller.currentPeer!
        XCTAssertEqual(runner.currentSnapshot().machine.state.revision, peerB.revision)
        XCTAssertEqual(controller.currentPeer?.revision, peerB.revision, "Stale removal with failing metadata load must preserve surviving currentPeer")
        XCTAssertNotNil(runner.currentSnapshot().storeErrorMessage)

        // Confirm Start still works with preserved currentPeer (once load recovers for signaling open).
        store.setFailLoads(false)
        runner.sendSync(.foreground(true))
        let survivingPeer = try XCTUnwrap(controller.currentPeer)
        runner.sendSync(.start(survivingPeer.id, revision: survivingPeer.revision))
        XCTAssertTrue(runner.currentSnapshot().machine.state.wanted)
    }

    func testPlantedAddressesAndSecretsNeverAppearInTerminalReasonBannersOrDiagnostics() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let sentinelIP = "100.64.10.99"
        let sentinelSecret = "SUPER_SECRET_PAIRING_KEY_999"
        let sentinelCode = 987_654

        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        capture.startError = NSError(
            domain: "com.unallowlisted.\(sentinelIP)",
            code: sentinelCode,
            userInfo: [NSLocalizedDescriptionKey: "secret \(sentinelSecret) on \(sentinelIP)"]
        )

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 5_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let halted = await waitUntil { !runner.currentSnapshot().machine.state.wanted && runner.currentSnapshot().machine.terminalReason != nil }
        XCTAssertTrue(halted)

        let snap1 = runner.currentSnapshot()
        let model1 = iPadSenderModel.from(
            machineState: snap1.machine.state,
            pairedMac: SenderStateCatalog.pairedMac,
            inputLevelDBFS: nil,
            networkQuality: .empty,
            settings: CaptureSettings(),
            nowMs: 5_000,
            haltReason: snap1.haltReason
        )
        let diag1 = runner.diagnosticsSnapshot().exportText()
        let reasonStr: String = snap1.machine.terminalReason.map { "\($0) \($0.diagnosticSummary)" } ?? ""
        let msgStr: String = snap1.machine.state.message ?? ""
        let titleStr: String = model1.guidanceBanner?.title ?? ""
        let bodyStr: String = model1.guidanceBanner?.message ?? ""
        let texts1: [String] = [reasonStr, msgStr, titleStr, bodyStr, diag1]
        for text in texts1 {
            XCTAssertFalse(text.contains(sentinelIP), "Leaked sentinel IP in: \(text)")
            XCTAssertFalse(text.contains(sentinelSecret), "Leaked sentinel secret in: \(text)")
            XCTAssertFalse(text.contains("\(sentinelCode)"), "Leaked unallowlisted error code in: \(text)")
        }

        // Now test allowlisted OSStatus error with planted sentinel in localizedDescription + runtime hardwareFailure string.
        capture.startError = NSError(
            domain: NSOSStatusErrorDomain,
            code: -10863,
            userInfo: [NSLocalizedDescriptionKey: "allowlisted \(sentinelSecret) \(sentinelIP)"]
        )
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let haltedOSStatus = await waitUntil {
            if case .failure(.captureStartFailed(let f)) = runner.currentSnapshot().machine.terminalReason {
                return f.detail == CaptureErrorDetail(domain: .osStatus, code: -10863)
            }
            return false
        }
        XCTAssertTrue(haltedOSStatus)
        let diagOS = runner.diagnosticsSnapshot().exportText()
        XCTAssertTrue(diagOS.contains("OSStatus:-10863"))
        XCTAssertFalse(diagOS.contains(sentinelIP))
        XCTAssertFalse(diagOS.contains(sentinelSecret))

        // Runtime CaptureState.hardwareFailure carrying planted sentinel string.
        capture.startError = nil
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running = await waitUntil { runner.currentSnapshot().machine.state.capture == .running }
        XCTAssertTrue(running)
        capture.emitState(.hardwareFailure("crash \(sentinelSecret) at \(sentinelIP)"))
        let haltedHW = await waitUntil {
            if case .failure(.hardwareFailure) = runner.currentSnapshot().machine.terminalReason { return true }
            return false
        }
        XCTAssertTrue(haltedHW)
        let diagHW = runner.diagnosticsSnapshot().exportText()
        XCTAssertFalse(diagHW.contains(sentinelIP))
        XCTAssertFalse(diagHW.contains(sentinelSecret))
    }

    func testTerminalReasonBannersForDirectRevokedByeBufferedApplyingRevokedByeRepeatedRefusalAndPermissionDenied() async throws {
        // (a) Direct bye("revoked") after channelOpen -> immediate halt with .pairingRevoked
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let clock = FakeSenderClock(startMs: 5_000)
            let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
            let rtcFactory = FakeSenderRTCLinkFactory()
            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: capture,
                signaling: FakeSenderSignaling(boundary: boundary),
                rtcFactory: rtcFactory,
                clock: clock,
                alarmScheduler: FakeSenderAlarmScheduler()
            )
            defer { runner.shutdown() }
            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))
            let verifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
            XCTAssertTrue(verifying)
            let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
            let link = try XCTUnwrap(rtcFactory.link(for: linkID))
            link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
            link.emit(.channelOpen)
            _ = await waitUntil { !link.sentControls.isEmpty }
            link.emit(.control(.bye(seq: 1, reason: "revoked")))
            let halted = await waitUntil { !runner.currentSnapshot().machine.state.wanted }
            XCTAssertTrue(halted)
            let snap = runner.currentSnapshot()
            XCTAssertEqual(snap.machine.terminalReason, .revokedByMac)
            XCTAssertEqual(snap.haltReason, .pairingRevoked)
            XCTAssertEqual(link.gateHistory.last, false)
            XCTAssertEqual(capture.stopCount, 1)
            let model = iPadSenderModel.from(
                machineState: snap.machine.state,
                pairedMac: SenderStateCatalog.pairedMac,
                inputLevelDBFS: nil,
                networkQuality: .empty,
                settings: CaptureSettings(),
                nowMs: 5_100,
                haltReason: snap.haltReason
            )
            XCTAssertTrue(model.guidanceBanner?.message.contains("revoked pairing") ?? false)
        }

        // (b) Buffered applying-time bye("revoked") completing on .applied(.success(()))
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let clock = FakeSenderClock(startMs: 5_000)
            let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
            let rtcFactory = FakeSenderRTCLinkFactory()
            let releaseApply = OSAllocatedUnfairLock<CheckedContinuation<Result<Void, SignalFailure>, Never>?>(initialState: nil)
            let enteredApply = OSAllocatedUnfairLock<Bool>(initialState: false)
            rtcFactory.onCreate = { link in
                link.applyHandler = { _, _ in
                    await withCheckedContinuation { cont in
                        releaseApply.withLock { $0 = cont }
                        enteredApply.withLock { $0 = true }
                    }
                }
            }
            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: capture,
                signaling: FakeSenderSignaling(boundary: boundary),
                rtcFactory: rtcFactory,
                clock: clock,
                alarmScheduler: FakeSenderAlarmScheduler()
            )
            defer { runner.shutdown() }
            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))
            let inApply = await waitUntil { enteredApply.withLock { $0 } }
            XCTAssertTrue(inApply)
            let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
            let link = try XCTUnwrap(rtcFactory.link(for: linkID))
            // Deliver channelOpen + bye("revoked") DURING .applying!
            link.emit(.channelOpen)
            link.emit(.control(.bye(seq: 1, reason: "revoked")))
            try? await Task.sleep(for: .milliseconds(30))
            // Still in applying until applyAnswer returns:
            XCTAssertTrue(runner.currentSnapshot().machine.state.wanted)
            // Now finish applyAnswer with .success(()) -> buffered revocation replays and halts immediately!
            releaseApply.withLock { c -> CheckedContinuation<Result<Void, SignalFailure>, Never>? in let v = c; c = nil; return v }?.resume(returning: .success(()))
            let halted = await waitUntil { !runner.currentSnapshot().machine.state.wanted }
            XCTAssertTrue(halted)
            XCTAssertEqual(runner.currentSnapshot().machine.terminalReason, .revokedByMac)
            XCTAssertEqual(runner.currentSnapshot().haltReason, .pairingRevoked)
            XCTAssertFalse(link.gateHistory.contains(true), "Buffered applying-time revocation must halt without opening audio gate")
        }

        // (c) Repeated notRecognised >= 15 s -> .notRecognisedRepeated with distinct banner
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let clock = FakeSenderClock(startMs: 5_000)
            let alarms = FakeSenderAlarmScheduler()
            let signaling = FakeSenderSignaling(boundary: boundary)
            signaling.openHandler = { _, _ in .failure(.notRecognised) }
            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: FakeSenderCapture(isSimulatorToneEnabled: true),
                signaling: signaling,
                rtcFactory: FakeSenderRTCLinkFactory(),
                clock: clock,
                alarmScheduler: alarms
            )
            defer { runner.shutdown() }
            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))
            var attempts = 0
            while runner.currentSnapshot().machine.state.wanted && attempts < 12 {
                _ = await waitUntil(timeoutSeconds: 15.0) { !alarms.activeAlarms.isEmpty || !runner.currentSnapshot().machine.state.wanted }
                if !runner.currentSnapshot().machine.state.wanted { break }
                if !alarms.fireNextDue(clock: clock) { break }
                attempts += 1
            }
            let halted = await waitUntil { !runner.currentSnapshot().machine.state.wanted }
            XCTAssertTrue(halted)
            let snap = runner.currentSnapshot()
            XCTAssertEqual(snap.machine.terminalReason, .repeatedlyRefused)
            XCTAssertEqual(snap.haltReason, .notRecognisedRepeated)
            let model = iPadSenderModel.from(
                machineState: snap.machine.state,
                pairedMac: SenderStateCatalog.pairedMac,
                inputLevelDBFS: nil,
                networkQuality: .empty,
                settings: CaptureSettings(),
                nowMs: clock.nowMs(),
                haltReason: snap.haltReason
            )
            XCTAssertTrue(model.guidanceBanner?.message.contains("refused several attempts") ?? false)
            XCTAssertNotEqual(model.guidanceBanner?.message, SenderStateCatalog.haltPairingRevoked.guidanceBanner?.message)
        }

        // (d) Direct .permission(epoch, granted: false) -> .permissionDenied
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let capture = FakeSenderCapture(isSimulatorToneEnabled: false)
            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: capture,
                signaling: FakeSenderSignaling(boundary: boundary),
                rtcFactory: FakeSenderRTCLinkFactory(),
                clock: FakeSenderClock(startMs: 5_000),
                alarmScheduler: FakeSenderAlarmScheduler(),
                requestRecordPermission: { false }
            )
            defer { runner.shutdown() }
            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))
            let halted = await waitUntil { !runner.currentSnapshot().machine.state.wanted }
            XCTAssertTrue(halted)
            XCTAssertEqual(runner.currentSnapshot().machine.terminalReason, .permissionDenied)
            XCTAssertEqual(runner.currentSnapshot().haltReason, .permissionDenied)
            XCTAssertEqual(capture.startCount, 0)
        }
    }

    func testPathChangedEmitsRecheckBoundaryAndCheckPermissionStatusResolvesWithoutSecondPrompt() async throws {
        // Part 1: .pathChanged emits LinkEffect.recheckBoundary on active link
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let clock = FakeSenderClock(startMs: 5_000)
            let rtcFactory = FakeSenderRTCLinkFactory()
            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: FakeSenderCapture(isSimulatorToneEnabled: true),
                signaling: FakeSenderSignaling(boundary: boundary),
                rtcFactory: rtcFactory,
                clock: clock,
                alarmScheduler: FakeSenderAlarmScheduler()
            )
            defer { runner.shutdown() }
            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))
            let verifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
            XCTAssertTrue(verifying)
            let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
            let link = try XCTUnwrap(rtcFactory.link(for: linkID))
            link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
            link.emit(.channelOpen)
            _ = await waitUntil { !link.sentControls.isEmpty }
            clock.advance(by: 50)
            link.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
            let connected = await waitUntil { runner.currentSnapshot().machine.isConnected }
            XCTAssertTrue(connected)

            XCTAssertEqual(link.recheckCount, 0)
            runner.sendSync(.pathChanged)
            XCTAssertEqual(link.recheckCount, 1, ".pathChanged must trigger machine-emitted LinkEffect.recheckBoundary")
        }

        // Part 2: Returning to foreground while permission is .pending emits .checkPermissionStatus without second prompt
        do {
            let store = InMemoryPairingStore()
            let peer = makePeer()
            try store.replaceLocal(peer)
            let capture = FakeSenderCapture(isSimulatorToneEnabled: false)
            let requestCalls = OSAllocatedUnfairLock(initialState: 0)
            let osStatus = OSAllocatedUnfairLock<CapturePermission>(initialState: .undetermined)
            let pendingCont = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
            let runner = SenderEffectRunner(
                localID: localID,
                store: store,
                capture: capture,
                signaling: FakeSenderSignaling(boundary: boundary),
                rtcFactory: FakeSenderRTCLinkFactory(),
                clock: FakeSenderClock(startMs: 5_000),
                alarmScheduler: FakeSenderAlarmScheduler(),
                requestRecordPermission: {
                    requestCalls.withLock { $0 += 1 }
                    return await withCheckedContinuation { cont in
                        pendingCont.withLock { $0 = cont }
                    }
                },
                checkRecordPermissionStatus: {
                    osStatus.withLock { $0 }
                }
            )
            defer {
                pendingCont.withLock { c -> CheckedContinuation<Bool, Never>? in let v = c; c = nil; return v }?.resume(returning: false)
                runner.shutdown()
            }
            runner.sendSync(.credential(active: peer.revision))
            runner.sendSync(.foreground(true))
            runner.sendSync(.start(peer.id, revision: peer.revision))
            let promptedOnce = await waitUntil { requestCalls.withLock { $0 == 1 } }
            XCTAssertTrue(promptedOnce)

            // User switches away to Settings, grants permission there, then returns active.
            runner.sendSync(.foreground(false))
            osStatus.withLock { $0 = .granted }
            runner.sendSync(.foreground(true))

            let started = await waitUntil { capture.startCount == 1 }
            XCTAssertTrue(started, "Returning to foreground after granting in Settings must start capture via checkPermissionStatus")
            XCTAssertEqual(requestCalls.withLock { $0 }, 1, "Must NOT trigger a second permission prompt")
        }
    }

    func testShutdownStepsEventShutdownDrainsCleanupAndRejectsLateEvents() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)
        let clock = FakeSenderClock(startMs: 5_000)
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let rtcFactory = FakeSenderRTCLinkFactory()
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let verifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(verifying)
        let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let link = try XCTUnwrap(rtcFactory.link(for: linkID))
        link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        link.emit(.channelOpen)
        _ = await waitUntil { !link.sentControls.isEmpty }
        clock.advance(by: 50)
        link.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let connected = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(connected)

        runner.shutdown()

        XCTAssertTrue(runner.currentSnapshot().machine.state.isShutdown)
        XCTAssertEqual(link.gateHistory.last, false)
        XCTAssertTrue(link.sentControls.contains {
            if case .bye(_, "stop") = $0 { return true }
            return false
        })
        XCTAssertEqual(capture.stopCount, 1)

        // Late start after shutdown must be rejected.
        runner.sendSync(.start(peer.id, revision: peer.revision))
        XCTAssertFalse(runner.currentSnapshot().machine.state.wanted)
        XCTAssertEqual(capture.startCount, 1)
    }

    #if DEBUG
    func testRevokeTimingLabelsPCMDeliverySeparatelyAndTracksDisposedLinkOutbound() async throws {
        // 1. PCM delivery timestamp must be labeled separately as `lastDeliveredMicPCMHostNs`
        //    (not conflated with RTP packets as `lastSentMicPacketHostNs`).
        var sampleTiming = SenderRevokeTimingSnapshot()
        sampleTiming.lastGateClosedHostNs = 1_000
        sampleTiming.lastDeliveredMicPCMHostNs = 2_000
        let sampleDict = sampleTiming.toDictionary()
        XCTAssertEqual(sampleDict["lastDeliveredMicPCMHostNs"] as? UInt64, 2_000)
        XCTAssertNil(sampleDict["lastSentMicPacketHostNs"], "Ambiguous key must not exist")

        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)
        let clock = FakeSenderClock(startMs: 5_000)
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let rtcFactory = FakeSenderRTCLinkFactory()
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        // Wire injectable PCM delivery tracker to verify reset_revoke_timing resets it.
        let pcmTracker = OSAllocatedUnfairLock<UInt64?>(initialState: 9_999_000)
        runner.performOnRunnerSync {
            runner.debugLastDeliveredMicPCMHostNsProvider = { pcmTracker.withLock { $0 } }
            runner.debugResetLastDeliveredMicPCMHostNs = { pcmTracker.withLock { $0 = nil } }
        }

        // Pre-existing stale PCM timestamp MUST be cleared by resetDebugRevokeTiming().
        XCTAssertEqual(runner.debugStageTimingsSnapshot().revoke.lastDeliveredMicPCMHostNs, 9_999_000)
        runner.resetDebugRevokeTiming()
        XCTAssertNil(
            runner.debugStageTimingsSnapshot().revoke.lastDeliveredMicPCMHostNs,
            "resetDebugRevokeTiming must clear process-wide PCM delivery timestamp"
        )

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let verifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(verifying)
        let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        var heldLink: FakeSenderRTCLink? = try XCTUnwrap(rtcFactory.link(for: linkID))
        heldLink?.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        heldLink?.emit(.channelOpen)
        _ = await waitUntil { !(heldLink?.sentControls.isEmpty ?? true) }
        clock.advance(by: 50)
        heldLink?.emit(.control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true)))
        let connected = await waitUntil { runner.currentSnapshot().machine.isConnected }
        XCTAssertTrue(connected)

        // Simulate live PCM delivery + outbound RTP transmission on the active link.
        heldLink?.deliveredPCMCallbacks = 120
        heldLink?.deliveredPCMFrames = 57_600
        heldLink?.outboundRTPPacketsSent = 85
        pcmTracker.withLock { $0 = 15_000_000 }

        let preAccounting = try XCTUnwrap(runner.debugPerLinkOutboundAccounting().first(where: { $0.linkID == linkID }))
        XCTAssertEqual(preAccounting.pcmDeliveredCallbacks, 120)
        XCTAssertEqual(preAccounting.pcmDeliveredFrames, 57_600)
        XCTAssertEqual(preAccounting.rtpPacketsSent, 85)
        XCTAssertFalse(preAccounting.disposed)
        XCTAssertFalse(preAccounting.teardownComplete)

        // Revoke via bye("revoked"): active link is disposed and torn down off runnerQueue.
        clock.advance(by: 50)
        heldLink?.emit(.control(.bye(seq: 2, reason: "revoked")))
        let halted = await waitUntil { !runner.currentSnapshot().machine.state.wanted }
        XCTAssertTrue(halted)

        // Wait until teardownQueue completes close() and updates per-link accounting.
        let teardownDone = await waitUntil {
            runner.debugPerLinkOutboundAccounting().first(where: { $0.linkID == linkID })?.teardownComplete == true
        }
        XCTAssertTrue(teardownDone, "Retained per-link accounting must observe teardown completion")

        // Active txPackets drops to 0 because active link is gone, but retained per-link accounting
        // MUST preserve non-zero PCM and RTP counters rather than comparing 0 == 0!
        XCTAssertEqual(runner.currentSnapshot().txAudioPackets, 0)
        let post1 = try XCTUnwrap(runner.debugPerLinkOutboundAccounting().first(where: { $0.linkID == linkID }))
        XCTAssertEqual(post1.pcmDeliveredCallbacks, 120)
        XCTAssertEqual(post1.pcmDeliveredFrames, 57_600)
        XCTAssertEqual(post1.rtpPacketsSent, 85)
        XCTAssertTrue(post1.disposed)
        XCTAssertTrue(post1.teardownComplete)
        XCTAssertFalse(post1.linkDeallocated, "Link is still strongly held by test to simulate a leaked link")

        // Simulate a leaked discarded link continuing to deliver live atomic PCM callbacks after revoke.
        // Note: `rtpPacketsSent` on `ProductionSenderRTCLink` is wrapper-cached `lastStatistics` (which stops
        // updating when `RTCLink.close()` cancels its stats timer); independent post-revoke outbound packet
        // quiescence is proven at the OS UDP socket layer (`nettop`) in `verify_link_checks.py` / `verify-link.sh`.
        heldLink?.deliveredPCMCallbacks = 123
        heldLink?.deliveredPCMFrames = 59_040
        heldLink?.outboundRTPPacketsSent = 89
        let postLeak = try XCTUnwrap(runner.debugPerLinkOutboundAccounting().first(where: { $0.linkID == linkID }))
        XCTAssertEqual(postLeak.pcmDeliveredCallbacks, 123, "Retained accounting must catch post-revoke PCM delivery on a leaked link")
        XCTAssertEqual(postLeak.pcmDeliveredFrames, 59_040)
        XCTAssertEqual(postLeak.rtpPacketsSent, 89, "Fake link updates retained cached counter when readable")

        // Release all strong references to the link so it deallocates cleanly; accounting must
        // report linkDeallocated == true while STILL preserving final non-zero counts!
        rtcFactory.releaseCreatedLinks()
        heldLink = nil
        let postDealloc = try XCTUnwrap(runner.debugPerLinkOutboundAccounting().first(where: { $0.linkID == linkID }))
        XCTAssertTrue(postDealloc.linkDeallocated, "Weak live reader must not retain disposed links")
        XCTAssertEqual(postDealloc.pcmDeliveredCallbacks, 123)
        XCTAssertEqual(postDealloc.pcmDeliveredFrames, 59_040)
        XCTAssertEqual(postDealloc.rtpPacketsSent, 89)
    }

    // MARK: - M2: Real RTCLink.setGate(true) timeout closes link with .unavailable and drives SenderEffectRunner recovery

    func testM2TimedOutRealSetGateTrueClosesLinkWithUnavailableAndRecoversSenderRunner() async throws {
        final class RealGateTestLink: SenderRTCLinkHandle, @unchecked Sendable {
            let id: UUID
            let rtcLink: RTCLink
            private let lock = NSLock()
            private var _onEvent: (@Sendable (LinkEvent) -> Void)?
            var onEvent: (@Sendable (LinkEvent) -> Void)? {
                get { lock.withLock { _onEvent } }
                set {
                    lock.withLock { _onEvent = newValue }
                    rtcLink.onEvent = newValue
                }
            }
            var lastStatistics: RTCStatisticsSnapshot? { rtcLink.lastStatistics }
            var lastNegotiatedCodec: NegotiatedAudioCodec? { rtcLink.lastNegotiatedCodec }
            init(id: UUID, rtcLink: RTCLink) { self.id = id; self.rtcLink = rtcLink }
            func prepareOffer() async -> Result<Data, SignalFailure> { .success(Data("v=0\r\n".utf8)) }
            func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure> { .success(()) }
            func setGate(_ open: Bool) { rtcLink.setGate(open) }
            @discardableResult func sendControl(_ control: Control) -> Bool { true }
            func recheckBoundary() { rtcLink.recheckBoundary() }
            func close(reason: SignalFailure) { rtcLink.close(reason: reason) }
            func emit(_ event: LinkEvent) { lock.withLock { _onEvent }?(event) }
        }
        final class RealGateTestFactory: SenderRTCLinkCreating, @unchecked Sendable {
            let fanOut: CaptureFanOut
            private let lock = NSLock()
            private var created: [UUID: RealGateTestLink] = [:]
            init(fanOut: CaptureFanOut) { self.fanOut = fanOut }
            func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
                let cfg = RTCLinkConfiguration(requireExplicitGate: true, statsPollIntervalMs: 0)
                let realLink = try RTCLink.makeSender(id: id, boundary: boundary, fanOut: fanOut, configuration: cfg)
                let wrap = RealGateTestLink(id: id, rtcLink: realLink)
                lock.withLock { created[id] = wrap }
                return wrap
            }
            func link(for id: UUID) -> RealGateTestLink? { lock.withLock { created[id] } }
        }

        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)

        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)
        let clock = FakeSenderClock(startMs: 5_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let factory = RealGateTestFactory(fanOut: fanOut)

        let runner = SenderEffectRunner(
            localID: localID, store: store, capture: capture, signaling: signaling,
            rtcFactory: factory, clock: clock, alarmScheduler: alarms, requestRecordPermission: { true }
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let reachedVerifying = await waitUntil { runner.currentSnapshot().machine.state.staged?.phase == .verifying }
        XCTAssertTrue(reachedVerifying)
        let linkID = try XCTUnwrap(runner.currentSnapshot().machine.state.staged?.id)
        let linkWrap = try XCTUnwrap(factory.link(for: linkID))

        // Narrow caller timeout only after initial link attach has succeeded, right before the deliberate stall!
        fanOut.debugSetCallerTimeoutNs(60_000_000)
        // Stall the real capture RT worker right before SenderEffectRunner emits `.gate(true)`!
        let stallRelease = fanOut.debugBeginWorkerStall()
        defer { stallRelease() }

        // Deliver verified transport + ctl open + selected health -> SenderMachine promotes link and emits `.gate(true)`!
        linkWrap.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkWrap.emit(.channelOpen)
        clock.advance(by: 50)
        linkWrap.emit(.control(.health(seq: 1, ack: 1, rx: 5, selected: true, output: true)))

        // Real `RTCLink.setGate(true)` times out on stalled worker -> closes with `.unavailable` ->
        // emits `.closed(.unavailable)` to `SenderEffectRunner` -> runner drops broken link (never stuck sending with dead gate)!
        let failedAndDropped = await waitUntil(timeoutSeconds: 15.0) {
            linkWrap.rtcLink.isClosed && runner.currentSnapshot().machine.state.active?.id != linkID
        }
        XCTAssertTrue(failedAndDropped, "M2: timed-out setGate(true) must close real RTCLink and move SenderEffectRunner out of broken active link")
        XCTAssertFalse(linkWrap.rtcLink.isAudioGateOpen)
        stallRelease()
    }
    #endif

    // MARK: - Island-Compatible Session-Scoped Epoch-Checked Mute

    func testSessionScopedUnmuteQueuedBehindStopDoesNothingAndPreservesMuteForNextStart() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 50_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        let suspendGate = OSAllocatedUnfairLock<Bool>(initialState: false)
        runner.setObserver { _ in
            _ = suspendGate.withLock { $0 }
        }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let running = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(running)
        let session1Epoch = runner.currentSnapshot().machine.state.epoch

        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: session1Epoch, muted: true))
        XCTAssertTrue(capture.muted)
        XCTAssertTrue(runner.currentSnapshot().machine.state.muted)

        suspendGate.withLock { $0 = true }

        let unmuteAccepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        runner.send(.stop)
        runner.setMuteIfCurrentSession(expectedEpoch: session1Epoch, muted: false) { accepted in
            unmuteAccepted.withLock { $0 = accepted }
        }

        let resolved = await waitUntil { unmuteAccepted.withLock { $0 != nil } }
        XCTAssertTrue(resolved)
        XCTAssertEqual(unmuteAccepted.withLock { $0 }, false)
        XCTAssertTrue(runner.currentSnapshot().machine.state.muted)

        runner.sendSync(.start(peer.id, revision: peer.revision))
        let restarted = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(restarted)
        XCTAssertEqual(capture.mutedAtStart.last, true)
        XCTAssertTrue(capture.muted)
        XCTAssertTrue(runner.currentSnapshot().machine.state.muted)
    }

    func testSessionScopedMuteTrueFromOldSessionDoesNothingWhileCurrentSessionActsAtOnce() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 60_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(running)
        let epoch1 = runner.currentSnapshot().machine.state.epoch
        XCTAssertFalse(capture.muted)

        let oldMuteAccepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        runner.send(.stop)
        runner.setMuteIfCurrentSession(expectedEpoch: epoch1, muted: true) { accepted in
            oldMuteAccepted.withLock { $0 = accepted }
        }
        let oldMuteDone = await waitUntil { oldMuteAccepted.withLock { $0 != nil } }
        XCTAssertTrue(oldMuteDone)
        XCTAssertEqual(oldMuteAccepted.withLock { $0 }, false)
        XCTAssertFalse(runner.currentSnapshot().machine.state.muted)

        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running2 = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(running2)
        let epoch2 = runner.currentSnapshot().machine.state.epoch
        XCTAssertNotEqual(epoch2, epoch1)
        XCTAssertFalse(capture.muted)

        XCTAssertFalse(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: true))
        XCTAssertFalse(capture.muted)

        capture.emitState(.interrupted("Phone call"))
        let paused = await waitUntil { runner.currentSnapshot().machine.state.capture != .running }
        XCTAssertTrue(paused)
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch2, muted: true))
        XCTAssertTrue(capture.muted)
        XCTAssertTrue(runner.currentSnapshot().machine.state.muted)
    }

    func testSessionScopedMuteRequiresCurrentSessionAndUnmuteRequiresRunningCaptureAndActualCaptureMuted() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let clock = FakeSenderClock(startMs: 70_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let signaling = FakeSenderSignaling(boundary: boundary)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(running)
        let epoch = runner.currentSnapshot().machine.state.epoch

        // Old/wrong epoch does nothing for both mute and unmute.
        XCTAssertFalse(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch + 99, muted: true))
        XCTAssertFalse(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch, muted: false))

        // Current epoch mute acts immediately; cover interruption rejects unmute.
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch, muted: true))
        capture.emitState(.microphoneCoveredOrMuted("Smart Folio cover closed"))
        let covered = await waitUntil { runner.currentSnapshot().machine.state.capture != .running }
        XCTAssertTrue(covered)
        XCTAssertTrue(runner.currentSnapshot().requiresTwoTapUnmute)
        XCTAssertFalse(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch, muted: false))
        XCTAssertTrue(capture.muted)

        // Resume capture: unmute requires actual capture.muted == true.
        capture.emitState(.running)
        let resumed = await waitUntil { runner.currentSnapshot().machine.state.capture == .running }
        XCTAssertTrue(resumed)
        capture.muted = false
        XCTAssertFalse(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch, muted: false))

        capture.muted = true
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch, muted: false))
        XCTAssertFalse(capture.muted)
        XCTAssertFalse(runner.currentSnapshot().machine.state.muted)
    }

    // MARK: - Island-Compatible expectedMuteOrder

    func testSessionScopedUnmuteChecksExpectedMuteOrderDirectlyOnRunnerQueue() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 80_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(running)
        let epoch = runner.currentSnapshot().machine.state.epoch

        // Mute -> muteOrder advances to order1.
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch, muted: true))
        let order1 = runner.currentSnapshot().muteOrder
        XCTAssertGreaterThan(order1, 0)

        // Newer unmute + mute in same epoch -> muteOrder advances to order3.
        runner.sendSync(.mute(false))
        runner.sendSync(.mute(true))
        let order3 = runner.currentSnapshot().muteOrder
        XCTAssertGreaterThan(order3, order1)
        XCTAssertTrue(capture.muted)

        // Stale unmute carrying order1 MUST be rejected on runnerQueue (both sync and async!).
        XCTAssertFalse(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch,
                muted: false,
                expectedMuteOrder: order1
            )
        )
        let asyncRejected = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        runner.setMuteIfCurrentSession(
            expectedEpoch: epoch,
            muted: false,
            expectedMuteOrder: order1
        ) { accepted in
            asyncRejected.withLock { $0 = accepted }
        }
        let resolvedReject = await waitUntil { asyncRejected.withLock { $0 != nil } }
        XCTAssertTrue(resolvedReject)
        XCTAssertEqual(asyncRejected.withLock { $0 }, false)
        XCTAssertTrue(capture.muted)
        XCTAssertTrue(runner.currentSnapshot().machine.state.muted)

        // Another explicit Mute while already muted advances muteOrder to order4.
        runner.sendSync(.mute(true))
        let order4 = runner.currentSnapshot().muteOrder
        XCTAssertGreaterThan(order4, order3)

        // Stale unmute carrying order3 is rejected; matching order4 is accepted!
        XCTAssertFalse(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch,
                muted: false,
                expectedMuteOrder: order3
            )
        )
        XCTAssertTrue(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch,
                muted: false,
                expectedMuteOrder: order4
            )
        )
        XCTAssertFalse(capture.muted)
        XCTAssertFalse(runner.currentSnapshot().machine.state.muted)

        // Mute never checks expectedMuteOrder (acts immediately even with nil or old order).
        XCTAssertTrue(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch,
                muted: true,
                expectedMuteOrder: order1
            )
        )
        XCTAssertTrue(capture.muted)
        XCTAssertTrue(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch,
                muted: true,
                expectedMuteOrder: nil
            )
        )
    }

    // MARK: - Interruption Latch Clearing Without .ended Notification

    func testInterruptionLatchClearsOnCaptureRecoveryWithoutEndedAndAcrossStopStartWhileKeepingTwoTap() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 90_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(running)
        let epoch1 = runner.currentSnapshot().machine.state.epoch

        // 1. Mute, then interruption begins (external audio session + capture onset + state).
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: true))
        runner.recordAudioInterruptionBegan()
        capture.emitInterruptionOnset()
        capture.emitState(.interrupted("Phone call"))
        let interrupted1 = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.isAudioInterrupted && snap.requiresTwoTapUnmute && snap.machine.state.capture != .running
        }
        XCTAssertTrue(interrupted1)

        // While interrupted, unmute is rejected.
        XCTAssertFalse(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: false))

        // 2. Capture recovers via generation-bearing callback + `.running` WITHOUT `recordAudioInterruptionEnded()`!
        capture.emitCaptureRecovered()
        capture.emitState(.running)
        let recovered1 = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.machine.state.capture == .running && !snap.isAudioInterrupted
        }
        XCTAssertTrue(recovered1, "Authoritative capture recovery must clear external interruption latch without .ended")
        let snapRecovered1 = runner.currentSnapshot()
        XCTAssertTrue(snapRecovered1.requiresTwoTapUnmute, "Two-tap requirement must stay after recovery")

        // Single-tap PiP Play is still blocked (two-tap stays!), while deliberate App Unmute succeeds!
        XCTAssertFalse(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch1,
                muted: false,
                expectedMuteOrder: snapRecovered1.muteOrder,
                origin: .floatingWindowPlay(
                    twoTapConfirmed: false,
                    knownCaptureInterruptionGeneration: snapRecovered1.captureInterruptionGeneration
                )
            )
        )
        XCTAssertTrue(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch1,
                muted: false,
                expectedMuteOrder: snapRecovered1.muteOrder,
                origin: .appButton
            )
        )
        XCTAssertFalse(capture.muted)
        XCTAssertFalse(runner.currentSnapshot().requiresTwoTapUnmute)

        // 3. Generation-matched capture recovery when `.interrupted` state delivery was coalesced:
        //    stale/wrong captureGen must NOT clear latch; matching captureGen MUST clear latch!
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: true))
        runner.recordAudioInterruptionBegan()
        runner.recordCaptureInterruptionOnset(epoch: epoch1, captureGen: 5)
        let latchedCoalesced = await waitUntil { runner.currentSnapshot().isAudioInterrupted }
        XCTAssertTrue(latchedCoalesced)

        // Wrong generation (0 and 4) must NOT clear the latch.
        runner.recordCaptureRecovered(epoch: epoch1, captureGen: 0)
        runner.recordCaptureRecovered(epoch: epoch1, captureGen: 4)
        XCTAssertTrue(runner.currentSnapshot().isAudioInterrupted)
        XCTAssertFalse(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: false))

        // Matching generation (5) clears the latch while keeping two-tap!
        runner.recordCaptureRecovered(epoch: epoch1, captureGen: 5)
        let clearedMatching = await waitUntil { !runner.currentSnapshot().isAudioInterrupted }
        XCTAssertTrue(clearedMatching)
        XCTAssertTrue(runner.currentSnapshot().requiresTwoTapUnmute)
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: false))
        XCTAssertFalse(capture.muted)

        // 4. Interruption without `.ended` across Stop -> Start: new successful start clears latch,
        //    keeps two-tap requirement, and deliberate unmute works!
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: true))
        runner.recordAudioInterruptionBegan()
        capture.emitState(.interrupted("Siri"))
        let interrupted2 = await waitUntil { runner.currentSnapshot().isAudioInterrupted }
        XCTAssertTrue(interrupted2)

        runner.sendSync(.stop)
        XCTAssertFalse(runner.currentSnapshot().machine.state.wanted)
        XCTAssertTrue(runner.currentSnapshot().requiresTwoTapUnmute)

        runner.sendSync(.start(peer.id, revision: peer.revision))
        let restarted = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.machine.state.wanted
                && snap.machine.state.captureStarted
                && snap.machine.state.capture == .running
                && !snap.isAudioInterrupted
        }
        XCTAssertTrue(restarted, "New successful start must clear stale external interruption latch without .ended")
        let snap2 = runner.currentSnapshot()
        XCTAssertTrue(snap2.requiresTwoTapUnmute, "Two-tap requirement must survive Stop + Start")
        XCTAssertTrue(capture.muted)
        XCTAssertTrue(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: snap2.machine.state.epoch,
                muted: false,
                expectedMuteOrder: snap2.muteOrder,
                origin: .appButton
            )
        )
        XCTAssertFalse(capture.muted)
        XCTAssertFalse(runner.currentSnapshot().machine.state.muted)
    }

    /// Step 1c: An ordinary `.running` callback in the same session must NOT clear the external
    /// interruption latch; only the generation-matched recovery callback or a new start clears it.
    func testStep1cOrdinaryRunningCallbackDoesNotClearSameSessionInterruptionLatch() async throws {
        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 95_000),
            alarmScheduler: FakeSenderAlarmScheduler()
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.wanted && st.captureStarted && st.capture == .running
        }
        XCTAssertTrue(running)
        let epoch1 = runner.currentSnapshot().machine.state.epoch

        // Mute and latch an external audio interruption + capture interruption onset in epoch1.
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: true))
        runner.recordAudioInterruptionBegan()
        let onsetGen = capture.emitInterruptionOnset()
        capture.emitState(.interrupted("Phone call"))
        let interrupted = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.isAudioInterrupted && snap.machine.state.capture != .running
        }
        XCTAssertTrue(interrupted)

        // Ordinary `.running` callback WITHOUT generation-bearing `onCaptureRecovered` must NOT clear latch!
        capture.emitState(.running)
        let captureRunningAgain = await waitUntil {
            runner.currentSnapshot().machine.state.capture == .running
        }
        XCTAssertTrue(captureRunningAgain)
        XCTAssertTrue(
            runner.currentSnapshot().isAudioInterrupted,
            "Ordinary .running callback must not clear same-session interruption latch"
        )
        XCTAssertFalse(
            runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: false, origin: .appButton),
            "Unmute must remain blocked until generation-matched recovery or new start"
        )

        // Generation-matched `onCaptureRecovered` clears the latch cleanly while preserving two-tap.
        capture.emitCaptureRecovered(gen: onsetGen)
        let clearedByGeneration = await waitUntil { !runner.currentSnapshot().isAudioInterrupted }
        XCTAssertTrue(clearedByGeneration)
        XCTAssertTrue(runner.currentSnapshot().requiresTwoTapUnmute)
        XCTAssertTrue(
            runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: false, origin: .appButton)
        )
        XCTAssertFalse(capture.muted)

        // New start (different epoch) still clears a latched interruption on `.running` without `.ended`.
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: true))
        runner.recordAudioInterruptionBegan()
        capture.emitState(.interrupted("Siri"))
        let latchedAgain = await waitUntil { runner.currentSnapshot().isAudioInterrupted }
        XCTAssertTrue(latchedAgain)

        runner.sendSync(.stop)
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let clearedByNewStart = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.machine.state.wanted
                && snap.machine.state.epoch > epoch1
                && snap.machine.state.capture == .running
                && !snap.isAudioInterrupted
        }
        XCTAssertTrue(clearedByNewStart)
    }

    // MARK: - Runner Acquires Background Stop Assertion Strictly Before capture.stop()

    func testRunnerAcquiresBackgroundStopAssertionStrictlyBeforeCaptureStop() async throws {
        final class RecordingAsserter: BackgroundExecutionAsserting, @unchecked Sendable {
            let log: OSAllocatedUnfairLock<[String]>
            init(log: OSAllocatedUnfairLock<[String]>) { self.log = log }
            func beginTask(named name: String, onExpiration: @escaping @Sendable () -> Void) -> (@Sendable () -> Void) {
                log.withLock { $0.append("beginTask") }
                return { [log] in log.withLock { $0.append("endTask") } }
            }
        }

        final class RecordingStopCapture: SenderCaptureDriving, @unchecked Sendable {
            var onState: (@MainActor @Sendable (CaptureState) -> Void)?
            var onInterruptionOnset: (@Sendable (UInt64) -> Void)?
            var onCaptureRecovered: (@Sendable (UInt64) -> Void)?
            var muted: Bool = false
            var levelDBFS: Float = -20.0
            var isSimulatorToneEnabled: Bool = true
            let log: OSAllocatedUnfairLock<[String]>
            init(log: OSAllocatedUnfairLock<[String]>) { self.log = log }
            func setAppActive(_ active: Bool) {}
            func start(_ settings: CaptureSettings) throws {
                let cb = onState
                Task { @MainActor in cb?(.running) }
            }
            func apply(_ settings: CaptureSettings) {}
            func retryNow() {}
            func stop() {
                log.withLock { $0.append("capture.stop") }
            }
        }

        let store = InMemoryPairingStore()
        let peer = makePeer()
        try store.replaceLocal(peer)

        let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        let asserter = RecordingAsserter(log: log)
        let coordinator = BackgroundStopAssertionCoordinator(asserter: asserter)
        let capture = RecordingStopCapture(log: log)

        let runner = SenderEffectRunner(
            localID: localID,
            store: store,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: FakeSenderRTCLinkFactory(),
            clock: FakeSenderClock(startMs: 80_000),
            alarmScheduler: FakeSenderAlarmScheduler(),
            backgroundStopCoordinator: coordinator
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))
        let running = await waitUntil { runner.currentSnapshot().machine.state.capture == .running }
        XCTAssertTrue(running)

        runner.sendSync(.stop)

        // Immediately after stop: beginTask MUST have occurred strictly before capture.stop,
        // and the assertion MUST still be held (not ended yet) until LiveActivityManager claims & releases it!
        XCTAssertEqual(log.withLock { $0 }, ["beginTask", "capture.stop"])

        let release = coordinator.claimOrAcquireForActivityEnd()
        XCTAssertEqual(log.withLock { $0 }, ["beginTask", "capture.stop"])
        release()
        XCTAssertEqual(log.withLock { $0 }, ["beginTask", "capture.stop", "endTask"])
    }

    // MARK: - Next-Fix Merge Regression Tests (Remote Mac Mute Unified with Single Runner Owner)

    func testRemoteMacMuteUnification_StaleUnmuteAfterAppAndPiP_RedundantMute_PersistBeforeConfirm_Interruption_Restart_Replacement() async throws {
        final class OrderedLogMuteStore: MuteStatePersisting, @unchecked Sendable {
            private let lock = NSLock()
            var state: PersistedMuteState
            var events: [String] = []

            init(initial: PersistedMuteState = PersistedMuteState(muted: false, requiresTwoTapUnmute: false)) {
                self.state = initial
            }

            func load() -> PersistedMuteState {
                lock.withLock { state }
            }

            func save(muted: Bool, requiresTwoTapUnmute: Bool) {
                lock.withLock {
                    state = PersistedMuteState(muted: muted, requiresTwoTapUnmute: requiresTwoTapUnmute)
                    events.append("store:save(\(muted),\(requiresTwoTapUnmute))")
                }
            }

            func appendEvent(_ label: String) {
                lock.withLock { events.append(label) }
            }

            func snapshotEvents() -> [String] {
                lock.withLock { events }
            }

            func clearEvents() {
                lock.withLock { events.removeAll() }
            }
        }

        let pairingStore = InMemoryPairingStore()
        let peer = makePeer()
        try pairingStore.replaceLocal(peer)

        let muteStore = OrderedLogMuteStore()
        let clock = FakeSenderClock(startMs: 100_000)
        let alarms = FakeSenderAlarmScheduler()
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let runner = SenderEffectRunner(
            localID: localID,
            store: pairingStore,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarms,
            muteStateStore: muteStore
        )
        defer { runner.shutdown() }

        runner.sendSync(.credential(active: peer.revision))
        runner.sendSync(.foreground(true))
        runner.sendSync(.start(peer.id, revision: peer.revision))

        let link1Ready = await waitUntil {
            runner.currentSnapshot().machine.state.staged?.committed == true
        }
        XCTAssertTrue(link1Ready)
        let link1 = try XCTUnwrap(rtcFactory.createdLinks.last)
        link1.onSendControl = { ctrl in
            if case let .state(_, _, _, muted, muteRev) = ctrl {
                muteStore.appendEvent("wire:state(muted=\(muted),rev=\(muteRev),capMuted=\(capture.muted),storeMuted=\(muteStore.load().muted))")
            }
        }

        func promoteLink(_ link: FakeSenderRTCLink, healthSeq: inout UInt64, rx: inout UInt64) async -> Bool {
            link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
            link.emit(.channelOpen)
            let stateSent = await waitUntil {
                link.sentControls.contains { if case .state = $0 { return true }; return false }
            }
            guard stateSent else { return false }
            let ack = link.sentControls.compactMap { ctrl -> UInt64? in
                if case let .state(s, _, _, _, _) = ctrl { return s }
                return nil
            }.max() ?? 1
            healthSeq += 1
            rx += 25
            link.emit(.control(.health(seq: healthSeq, ack: ack, rx: rx, selected: true, output: true)))
            return await waitUntil {
                runner.currentSnapshot().machine.state.active?.id == link.id
                    && runner.currentSnapshot().machine.state.active?.healthy == true
            }
        }

        var seq1: UInt64 = 0
        var rx1: UInt64 = 0
        let promoted1 = await promoteLink(link1, healthSeq: &seq1, rx: &rx1)
        XCTAssertTrue(promoted1)

        // 1. Single counter check: muteOrder == machine.state.muteRevision == 0 initially.
        var snap = runner.currentSnapshot()
        XCTAssertEqual(snap.muteOrder, 0)
        XCTAssertEqual(snap.machine.state.muteRevision, 0)
        let epoch1 = snap.machine.state.epoch

        // 2. Remote Mac MUTE (id=1, observedMuteRev=0) -> applies capture.muted=true AND persists BEFORE sending wire .state!
        muteStore.clearEvents()
        seq1 += 1
        link1.emit(.control(.muteRequest(seq: seq1, id: 1, muted: true, muteRev: 0)))
        let macMuted = await waitUntil {
            let s = runner.currentSnapshot()
            return s.machine.state.muted && s.muteOrder == 1 && s.machine.state.muteRevision == 1
        }
        XCTAssertTrue(macMuted)
        XCTAssertTrue(capture.muted)
        XCTAssertTrue(muteStore.load().muted)
        let events1 = muteStore.snapshotEvents()
        let saveIdx = try XCTUnwrap(events1.firstIndex(of: "store:save(true,false)"), "Expected store save in \(events1)")
        let wireIdx = try XCTUnwrap(
            events1.firstIndex(of: "wire:state(muted=true,rev=1,capMuted=true,storeMuted=true)"),
            "Expected wire confirmation with capture & store already muted in \(events1)"
        )
        XCTAssertLessThan(saveIdx, wireIdx, "Capture mute and persistence MUST complete BEFORE sending wire confirmation")

        // 3. Stale Floating-Window Play unmute after Mac Mute (stale expectedMuteOrder: 0 != 1) -> REJECTED!
        XCTAssertFalse(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch1,
                muted: false,
                expectedMuteOrder: 0,
                requireActiveAudioPath: true,
                origin: .floatingWindowPlay(twoTapConfirmed: true, knownCaptureInterruptionGeneration: 0)
            )
        )
        XCTAssertTrue(capture.muted)
        XCTAssertEqual(runner.currentSnapshot().muteOrder, 1)

        // 4. Redundant Mac MUTE (already muted, stale observedMuteRev=0, fresh id=2) -> STILL ACCEPTED, advances single counter 1 -> 2, confirms on wire!
        seq1 += 1
        link1.emit(.control(.muteRequest(seq: seq1, id: 2, muted: true, muteRev: 0)))
        let redundantConfirmed = await waitUntil {
            let s = runner.currentSnapshot()
            return s.muteOrder == 2 && s.machine.state.muteRevision == 2
                && link1.sentControls.contains {
                    if case .state(_, _, _, muted: true, muteRev: 2) = $0 { return true }
                    return false
                }
        }
        XCTAssertTrue(redundantConfirmed)

        // Stale Floating-Window Play carrying pre-redundant-mute order 1 -> REJECTED!
        XCTAssertFalse(
            runner.setMuteIfCurrentSessionSync(
                expectedEpoch: epoch1,
                muted: false,
                expectedMuteOrder: 1,
                requireActiveAudioPath: true,
                origin: .floatingWindowPlay(twoTapConfirmed: true, knownCaptureInterruptionGeneration: 0)
            )
        )
        XCTAssertTrue(capture.muted)

        // 5. Duplicate request ID (id=2 again with fresh seq) -> IGNORED completely (counter stays 2)!
        let sentCountBeforeDup = link1.sentControls.count
        seq1 += 1
        link1.emit(.control(.muteRequest(seq: seq1, id: 2, muted: true, muteRev: 2)))
        _ = runner.currentSnapshot()
        XCTAssertEqual(runner.currentSnapshot().muteOrder, 2)
        XCTAssertEqual(link1.sentControls.count, sentCountBeforeDup)

        // 6. Stale Mac UNMUTE after App Mute & after Floating-Window Pause -> REJECTED, counter stays unchanged, answered with current state!
        //    First App unmutes (2 -> 3), then Floating-Window Pause mutes (3 -> 4).
        XCTAssertTrue(runner.setMuteIfCurrentSessionSync(expectedEpoch: epoch1, muted: false, expectedMuteOrder: 2, origin: .appButton))
        XCTAssertEqual(runner.currentSnapshot().muteOrder, 3)
        runner.setMute(true, origin: .floatingWindowPause)
        let pipMuted = await waitUntil { runner.currentSnapshot().muteOrder == 4 && runner.currentSnapshot().machine.state.muted }
        XCTAssertTrue(pipMuted)

        let statesBeforeRefusal = link1.sentControls.count
        seq1 += 1
        link1.emit(.control(.muteRequest(seq: seq1, id: 3, muted: false, muteRev: 2))) // stale order 2 != 4!
        let refusalReplied = await waitUntil { link1.sentControls.count > statesBeforeRefusal }
        XCTAssertTrue(refusalReplied)
        XCTAssertTrue(capture.muted, "Stale Mac unmute after floating-window mute must NOT open capture")
        XCTAssertEqual(runner.currentSnapshot().muteOrder, 4, "Refused Mac unmute must NOT advance muteOrder")
        XCTAssertEqual(runner.currentSnapshot().machine.state.muteRevision, 4)
        if case let .state(_, _, _, muted, rev) = link1.sentControls.last {
            XCTAssertTrue(muted)
            XCTAssertEqual(rev, 4)
        } else {
            XCTFail("Expected immediate refusal state reply, got \(String(describing: link1.sentControls.last))")
        }

        // 7. Interruption blocks Mac UNMUTE even with matching muteOrder == 4, while Mac MUTE still acts during interruption!
        runner.recordAudioInterruptionBegan()
        let intGen = capture.emitInterruptionOnset()
        capture.emitState(.interrupted("Call"))
        let interrupted = await waitUntil { runner.currentSnapshot().isAudioInterrupted }
        XCTAssertTrue(interrupted)

        let statesBeforeIntRefusal = link1.sentControls.count
        seq1 += 1
        link1.emit(.control(.muteRequest(seq: seq1, id: 4, muted: false, muteRev: 4))) // exact order, but interrupted!
        let intRefused = await waitUntil { link1.sentControls.count > statesBeforeIntRefusal }
        XCTAssertTrue(intRefused)
        XCTAssertTrue(capture.muted, "Mac unmute during interruption must be rejected")
        XCTAssertEqual(runner.currentSnapshot().muteOrder, 4)

        // Recover from interruption via generation-matched capture recovery (without `.ended`!) and refresh health.
        capture.emitCaptureRecovered(gen: intGen)
        capture.emitState(.running)
        let recovered = await waitUntil { !runner.currentSnapshot().isAudioInterrupted && runner.currentSnapshot().machine.state.capture == .running }
        XCTAssertTrue(recovered)
        let latestAck = link1.sentControls.compactMap { ctrl -> UInt64? in
            if case let .state(s, _, _, _, _) = ctrl { return s }; return nil
        }.max() ?? 1
        seq1 += 1
        rx1 += 25
        link1.emit(.control(.health(seq: seq1, ack: latestAck, rx: rx1, selected: true, output: true)))
        _ = await waitUntil { runner.currentSnapshot().machine.isSending(at: clock.nowMs()) == false && runner.currentSnapshot().machine.state.active?.rx == rx1 }

        // 8. Valid Mac UNMUTE with matching link, credential, epoch, order==4, running, active path -> ACCEPTED (4 -> 5) and clears two-tap!
        seq1 += 1
        link1.emit(.control(.muteRequest(seq: seq1, id: 5, muted: false, muteRev: 4)))
        let macUnmuted = await waitUntil {
            let s = runner.currentSnapshot()
            return !s.machine.state.muted && s.muteOrder == 5 && s.machine.state.muteRevision == 5
        }
        XCTAssertTrue(macUnmuted)
        XCTAssertFalse(capture.muted)
        XCTAssertFalse(runner.currentSnapshot().requiresTwoTapUnmute)
        XCTAssertFalse(muteStore.load().muted)
        XCTAssertFalse(muteStore.load().requiresTwoTapUnmute)

        // 9. Replacement link: Mac mutes on link1 (5 -> 6), then link1 closes and link2 replaces it.
        //    Late Mac UNMUTE arriving on old link1 (id=7, muteRev=6) MUST DO NOTHING!
        seq1 += 1
        link1.emit(.control(.muteRequest(seq: seq1, id: 6, muted: true, muteRev: 5)))
        let mutedBeforeReplace = await waitUntil { runner.currentSnapshot().muteOrder == 6 && runner.currentSnapshot().machine.state.muted }
        XCTAssertTrue(mutedBeforeReplace)

        link1.emit(.closed(.timeout))
        let link2Created = await waitUntil {
            rtcFactory.createdLinks.count >= 2 && runner.currentSnapshot().machine.state.staged?.committed == true
        }
        XCTAssertTrue(link2Created)
        let link2 = try XCTUnwrap(rtcFactory.createdLinks.last)
        XCTAssertNotEqual(link2.id, link1.id)
        var seq2: UInt64 = 0
        var rx2: UInt64 = 0
        let promoted2 = await promoteLink(link2, healthSeq: &seq2, rx: &rx2)
        XCTAssertTrue(promoted2)

        // Deliver late unmute from OLD link1 directly into SenderMachine/runner -> MUST BE IGNORED!
        runner.sendSync(.link(epoch: epoch1, id: link1.id, .control(.muteRequest(seq: seq1 + 1, id: 7, muted: false, muteRev: 6))))
        XCTAssertTrue(capture.muted, "Late Mac unmute from replaced link1 must NEVER open capture")
        XCTAssertEqual(runner.currentSnapshot().muteOrder, 6)

        // 10. Restart persistence: shutdown while muted by Mac -> recreate runner with same MuteStateStore ->
        //     starts muted (muteOrder resets to 0 on new process) -> fresh Mac Unmute(muteRev: 0) succeeds!
        runner.shutdown()
        XCTAssertTrue(muteStore.load().muted)

        let capture2 = FakeSenderCapture(isSimulatorToneEnabled: true)
        let rtcFactory2 = FakeSenderRTCLinkFactory()
        let saved = muteStore.load()
        var initState2 = MachineState()
        initState2.muted = saved.muted
        let runner2 = SenderEffectRunner(
            localID: localID,
            store: pairingStore,
            capture: capture2,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: rtcFactory2,
            clock: FakeSenderClock(startMs: 200_000),
            alarmScheduler: FakeSenderAlarmScheduler(),
            initialMachine: SenderMachine(state: initState2),
            muteStateStore: muteStore,
            initialRequiresTwoTapUnmute: saved.requiresTwoTapUnmute
        )
        defer { runner2.shutdown() }

        XCTAssertTrue(capture2.muted, "Reconstructed runner must start muted after Mac mute + restart")
        runner2.sendSync(.credential(active: peer.revision))
        runner2.sendSync(.foreground(true))
        runner2.sendSync(.start(peer.id, revision: peer.revision))
        let restartedReady = await waitUntil { runner2.currentSnapshot().machine.state.staged?.committed == true }
        XCTAssertTrue(restartedReady)
        let link3 = try XCTUnwrap(rtcFactory2.createdLinks.last)
        link3.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        link3.emit(.channelOpen)
        _ = await waitUntil { link3.sentControls.contains { if case .state = $0 { return true }; return false } }
        let ack3 = link3.sentControls.compactMap { ctrl -> UInt64? in
            if case let .state(s, _, _, _, _) = ctrl { return s }; return nil
        }.max() ?? 1
        link3.emit(.control(.health(seq: 1, ack: ack3, rx: 25, selected: true, output: true)))
        let active3 = await waitUntil { runner2.currentSnapshot().machine.state.active?.healthy == true }
        XCTAssertTrue(active3)
        XCTAssertTrue(capture2.muted)
        XCTAssertEqual(runner2.currentSnapshot().muteOrder, 0)

        // Fresh Mac Unmute carrying muteRev=0 opens mic after restart!
        link3.emit(.control(.muteRequest(seq: 2, id: 1, muted: false, muteRev: 0)))
        let unmutedAfterRestart = await waitUntil { !runner2.currentSnapshot().machine.state.muted && runner2.currentSnapshot().muteOrder == 1 }
        XCTAssertTrue(unmutedAfterRestart)
        XCTAssertFalse(capture2.muted)
    }

    /// regression (macisland3-review): User presses and holds iPad Unmute at order 1,
    /// Mac sends Mute (advancing order 1 -> 2), the iPad receives that snapshot on MainActor
    /// BEFORE the user releases the button, and SwiftUI re-renders the button with order 2.
    /// Releasing the held Unmute MUST still submit the press-time order 1 and be REFUSED so the
    /// microphone stays muted; a subsequent fresh Unmute press+release at order 2 succeeds.
    @MainActor
    func testHeldIPadUnmuteRefusedWhenMacMuteSnapshotArrivesBeforeRelease() async throws {
        let pairingStore = InMemoryPairingStore()
        let peer = makePeer()
        try pairingStore.replaceLocal(peer)

        let muteStore = InMemoryMuteStoreForTests()
        let clock = FakeSenderClock(startMs: 280_000)
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let suiteName = "do.claude.skymic.tests.heldunmute.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let composer = iPadAppComposer(
            localID: localID,
            localName: "iPad Pro",
            pairingStore: pairingStore,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: FakeSenderAlarmScheduler(),
            muteStateStore: muteStore,
            userDefaults: defaults,
            isApplicationActive: { true },
            installSystemMonitors: false,
            startRefreshTimer: false,
            initialPeerForTesting: peer
        )
        defer { composer.shutdown() }

        composer.start()
        let ready = await waitUntil { composer.runner.currentSnapshot().machine.state.staged?.committed == true }
        XCTAssertTrue(ready)
        let link = try XCTUnwrap(rtcFactory.createdLinks.last)
        link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        link.emit(.channelOpen)
        _ = await waitUntil { link.sentControls.contains { if case .state = $0 { return true }; return false } }
        let ack = link.sentControls.compactMap { ctrl -> UInt64? in
            if case let .state(s, _, _, _, _) = ctrl { return s }; return nil
        }.max() ?? 1
        link.emit(.control(.health(seq: 1, ack: ack, rx: 25, selected: true, output: true)))
        let active = await waitUntil { composer.model.isSending }
        XCTAssertTrue(active)

        // 1. Mute so iPad UI renders "Unmute" at muteOrder == 1 in the running session.
        composer.setMute(true, origin: .appButton)
        let uiSawOrder1 = await waitUntil {
            composer.model.muted
                && composer.model.muteOrder == 1
                && composer.lastAppliedRunnerMuteOrderForTesting == 1
        }
        XCTAssertTrue(uiSawOrder1)
        let epoch1 = composer.model.captureEpoch

        // 2. iPad user presses and holds "Unmute" at order 1.
        let tracker = MuteButtonPressTracker()
        let pressBeginBinding = LinkedSenderView.makeMuteButtonBinding(
            model: composer.model,
            tracker: tracker,
            onSetMute: composer.senderActions.onSetMute
        )
        XCTAssertEqual(
            pressBeginBinding.renderedRequest,
            MuteButtonRequest(targetMuted: false, captureEpoch: epoch1, muteOrder: 1, wasRunning: true)
        )
        pressBeginBinding.handlePressChanged(true)
        XCTAssertEqual(tracker.capturedRequestForTesting, pressBeginBinding.renderedRequest)

        // 3. While the button is still held, Mac sends Mute -> iPad accepts it and advances order 1 -> 2,
        //    AND the iPad MainActor receives that snapshot BEFORE the user releases the button!
        link.emit(.control(.muteRequest(seq: 2, id: 1, muted: true, muteRev: 1)))
        let uiReceivedMacMuteSnapshotBeforeRelease = await waitUntil {
            composer.model.muted
                && composer.model.muteOrder == 2
                && composer.lastAppliedRunnerMuteOrderForTesting == 2
        }
        XCTAssertTrue(
            uiReceivedMacMuteSnapshotBeforeRelease,
            "Snapshot of Mac's mute (order 2) must arrive on MainActor BEFORE button release"
        )

        // 4. SwiftUI re-renders the button from the updated model (order 2), and the user releases!
        //    The held press MUST submit the press-time order 1 and be REFUSED by the runner.
        let reRenderedBeforeRelease = LinkedSenderView.makeMuteButtonBinding(
            model: composer.model,
            tracker: tracker,
            onSetMute: composer.senderActions.onSetMute
        )
        XCTAssertEqual(reRenderedBeforeRelease.renderedRequest.muteOrder, 2)
        reRenderedBeforeRelease.activate()
        reRenderedBeforeRelease.handlePressChanged(false)
        _ = composer.runner.currentSnapshot()
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(capture.muted, "Held Unmute released after Mac mute snapshot arrived MUST be refused")
        XCTAssertTrue(composer.runner.currentSnapshot().machine.state.muted)
        XCTAssertEqual(composer.runner.currentSnapshot().muteOrder, 2)
        XCTAssertTrue(composer.model.muted)

        // 5. Liveness: a fresh Unmute press+release started AFTER seeing order 2 succeeds cleanly.
        let freshUnmuteBinding = LinkedSenderView.makeMuteButtonBinding(
            model: composer.model,
            tracker: tracker,
            onSetMute: composer.senderActions.onSetMute
        )
        XCTAssertEqual(freshUnmuteBinding.renderedRequest.muteOrder, 2)
        freshUnmuteBinding.handlePressChanged(true)
        freshUnmuteBinding.activate()
        let unmutedCleanly = await waitUntil {
            !composer.runner.currentSnapshot().machine.state.muted
                && !capture.muted
                && composer.model.muteOrder == 3
        }
        XCTAssertTrue(unmutedCleanly, "Fresh Unmute started at order 2 must succeed")
    }

    @MainActor
    func testRemoteMacMuteWithDelayedSnapshotDeliveryDisarmsFloatingControlAndRejectsStaleAppUnmute() async throws {
        let pairingStore = InMemoryPairingStore()
        let peer = makePeer()
        try pairingStore.replaceLocal(peer)

        let muteStore = InMemoryMuteStoreForTests()
        let clock = FakeSenderClock(startMs: 300_000)
        let capture = FakeSenderCapture(isSimulatorToneEnabled: true)
        let rtcFactory = FakeSenderRTCLinkFactory()

        let suiteName = "do.claude.skymic.tests.delayedmac.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let gateLock = OSAllocatedUnfairLock<(hold: Bool, buffered: [SenderRunnerSnapshot])>(initialState: (false, []))
        var deliverNow: (@Sendable (SenderRunnerSnapshot) -> Void)?
        var floatingDriver: TestDelayedFloatingControlDriver?

        let composer = iPadAppComposer(
            localID: localID,
            localName: "iPad Pro",
            pairingStore: pairingStore,
            capture: capture,
            signaling: FakeSenderSignaling(boundary: boundary),
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: FakeSenderAlarmScheduler(),
            muteStateStore: muteStore,
            userDefaults: defaults,
            floatingControlDriverFactory: {
                let drv = TestDelayedFloatingControlDriver(nowNs: { clock.nowMs() &* 1_000_000 })
                floatingDriver = drv
                return drv
            },
            isApplicationActive: { true },
            installSystemMonitors: false,
            startRefreshTimer: false,
            initialPeerForTesting: peer,
            snapshotObserverInterceptor: { base in
                deliverNow = base
                return { snap in
                    let shouldHold = gateLock.withLock { st -> Bool in
                        if st.hold {
                            st.buffered.append(snap)
                            return true
                        }
                        return false
                    }
                    if !shouldHold {
                        base(snap)
                    }
                }
            }
        )
        defer { composer.shutdown() }

        composer.start()
        let ready = await waitUntil { composer.runner.currentSnapshot().machine.state.staged?.committed == true }
        XCTAssertTrue(ready)
        let link = try XCTUnwrap(rtcFactory.createdLinks.last)
        link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        link.emit(.channelOpen)
        _ = await waitUntil { link.sentControls.contains { if case .state = $0 { return true }; return false } }
        var inboundSeq: UInt64 = 0
        var inboundRx: UInt64 = 0
        func refreshMacHealth() async {
            let ack = link.sentControls.compactMap { ctrl -> UInt64? in
                if case let .state(s, _, _, _, _) = ctrl { return s }; return nil
            }.max() ?? 1
            inboundSeq += 1
            inboundRx += 25
            link.emit(.control(.health(seq: inboundSeq, ack: ack, rx: inboundRx, selected: true, output: true)))
            let targetRx = inboundRx
            _ = await waitUntil { composer.runner.currentSnapshot().machine.state.active?.rx == targetRx }
        }
        await refreshMacHealth()
        let active = await waitUntil { composer.model.isSending }
        XCTAssertTrue(active)

        // Enable & open the floating control window, advance past the 1.5 s post-open guard,
        // require two-tap via an interruption + recovery cycle, and mute at muteOrder=1.
        composer.floatingControlEnabled = true
        let drv = try XCTUnwrap(floatingDriver)
        drv.simulateOpen(userInitiated: true)
        clock.advance(by: 1_600)
        drv.simulatePostOpenGuardExpired()

        composer.setMute(true, origin: .appButton)
        let uiSawMuted = await waitUntil { composer.model.muted && composer.lastAppliedRunnerMuteOrderForTesting == 1 }
        XCTAssertTrue(uiSawMuted)

        composer.handleAudioInterruptionBegan()
        let intGen = capture.emitInterruptionOnset()
        capture.emitState(.interrupted("Phone call"))
        let interrupted = await waitUntil { composer.runner.currentSnapshot().isAudioInterrupted }
        XCTAssertTrue(interrupted)

        capture.emitCaptureRecovered(gen: intGen)
        capture.emitState(.running)
        composer.handleAudioInterruptionEnded()
        let captureRecoveredRunning = await waitUntil {
            let snap = composer.runner.currentSnapshot()
            return snap.machine.state.capture == .running && !snap.isAudioInterrupted
        }
        XCTAssertTrue(captureRecoveredRunning)
        await refreshMacHealth()
        let readyForTwoTap = await waitUntil {
            !composer.runner.currentSnapshot().isAudioInterrupted
                && drv.requiresTwoTapUnmute
                && drv.playEligibility == .needsTwoTapsToUnmute
        }
        XCTAssertTrue(readyForTwoTap, "Floating control must require two-tap unmute after interruption recovery")

        // Arm the floating control's two-tap unmute prompt (first Play tap).
        drv.simulateSetPlaying(true)
        XCTAssertEqual(drv.playEligibility, .tapAgainToUnmute, "First Play tap must arm the floating control")
        let disarmCountBeforeMacMute = drv.notifyExternalMuteCount

        // Hold snapshots to MainActor! Meanwhile Mac sends redundant MUTE (advances muteOrder 1 -> 2)!
        gateLock.withLock { $0.hold = true }
        inboundSeq += 1
        link.emit(.control(.muteRequest(seq: inboundSeq, id: 1, muted: true, muteRev: 1)))
        let runnerAdvanced = await waitUntil { composer.runner.currentSnapshot().muteOrder == 2 }
        XCTAssertTrue(runnerAdvanced)
        XCTAssertEqual(composer.lastAppliedRunnerMuteOrderForTesting, 1, "UI snapshot is still delayed at order 1")

        // User taps App Unmute based on stale UI snapshot (order 1) -> MUST BE REJECTED because Mac mute advanced order to 2!
        composer.setMute(false, origin: .appButton)
        _ = composer.runner.currentSnapshot()
        XCTAssertTrue(capture.muted, "Stale App Unmute captured before Mac mute snapshot arrived must NOT open mic")
        XCTAssertTrue(composer.runner.currentSnapshot().machine.state.muted)
        XCTAssertEqual(composer.runner.currentSnapshot().muteOrder, 2)

        // Release delayed snapshots -> MainActor receives order 2 AND MUST DISARM the floating control!
        let buffered = gateLock.withLock { st -> [SenderRunnerSnapshot] in
            st.hold = false
            let out = st.buffered
            st.buffered.removeAll()
            return out
        }
        for s in buffered { deliverNow?(s) }
        let caughtUp = await waitUntil { composer.lastAppliedRunnerMuteOrderForTesting == 2 }
        XCTAssertTrue(caughtUp)
        XCTAssertGreaterThan(
            drv.notifyExternalMuteCount,
            disarmCountBeforeMacMute,
            "Arriving Mac mute snapshot must invoke notifyExternalMute() to disarm floating control"
        )
        XCTAssertEqual(
            drv.playEligibility,
            .needsTwoTapsToUnmute,
            "Floating control must be disarmed (not .tapAgainToUnmute) after delayed Mac mute snapshot arrives"
        )

        // Behavioral proof of disarming: a single Play tap after 500 ms only re-arms (does NOT unmute),
        // and only a second Play tap after another 500 ms unmutes!
        clock.advance(by: 500)
        await refreshMacHealth()
        drv.simulateSetPlaying(true)
        _ = composer.runner.currentSnapshot()
        XCTAssertEqual(drv.playEligibility, .tapAgainToUnmute, "First tap after disarm must only re-arm")
        XCTAssertTrue(capture.muted, "Single tap after Mac-mute disarm must NOT unmute microphone")
        XCTAssertEqual(composer.runner.currentSnapshot().muteOrder, 2)

        clock.advance(by: 500)
        await refreshMacHealth()
        drv.simulateSetPlaying(true)
        let unmutedAfterTwoFreshTaps = await waitUntil {
            !composer.runner.currentSnapshot().machine.state.muted
                && !capture.muted
                && composer.runner.currentSnapshot().muteOrder == 3
        }
        XCTAssertTrue(unmutedAfterTwoFreshTaps, "Two fresh Play taps after disarm must unmute cleanly")
    }
}

@MainActor
private final class TestDelayedFloatingControlDriver: FloatingControlDriving {
    private var sm: FloatingControlStateMachine
    private let nowNs: () -> UInt64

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
        simulateOpen(userInitiated: true)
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

    func simulateOpen(userInitiated: Bool) {
        if userInitiated {
            sm.noteUserInitiatedPiPStart(nowNs: nowNs())
        }
        execute(sm.handlePiPWillStart(nowNs: nowNs()))
        execute(sm.handlePiPDidStart(nowNs: nowNs()))
    }

    func simulateSetPlaying(_ playing: Bool) {
        execute(sm.handlePiPSetPlaying(playing, nowNs: nowNs()))
    }

    func simulatePostOpenGuardExpired() {
        execute(sm.handlePostOpenGuardExpired(nowNs: nowNs()))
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

private final class InMemoryMuteStoreForTests: MuteStatePersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var state = PersistedMuteState(muted: false, requiresTwoTapUnmute: false)
    func load() -> PersistedMuteState { lock.withLock { state } }
    func save(muted: Bool, requiresTwoTapUnmute: Bool) {
        lock.withLock { state = PersistedMuteState(muted: muted, requiresTwoTapUnmute: requiresTwoTapUnmute) }
    }
}
