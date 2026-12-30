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
        lock.withLock { sentControls.append(control) }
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
        timeoutSeconds: TimeInterval = 2.0,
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
        timeoutSeconds: TimeInterval = 2.0,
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
                if case .state(seq: 1, ack: 0, capture: "running", muted: false) = $0 { return true }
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
            onDismissRequested: {}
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
                _ = releaseWake.wait(timeout: .now() + .seconds(3))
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
        XCTAssertEqual(wakeSuspended.wait(timeout: .now() + .seconds(2)), .success)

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

            rtcFactory.onCreate = { link in
                link.prepareHandler = { l in
                    l.emit(.prepared(.success(l.offerSDP)))
                    try? await Task.sleep(for: .milliseconds(25))
                    return .failure(.internalError) // duplicate Task return after callback
                }
                link.applyHandler = { l, _ in
                    l.emit(.applied(.success(())))
                    try? await Task.sleep(for: .milliseconds(25))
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
            try? await Task.sleep(for: .milliseconds(60))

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
            await runner.measureDebugControlEchoRTT(count: 3, intervalMs: 10, timeoutMs: 1_000)
        }
        var repliedPings = Set<UInt64>()
        var pongSeq: UInt64 = 2
        let deadline = Date().addingTimeInterval(2.0)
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
        for rtt in samples {
            XCTAssertGreaterThanOrEqual(rtt, 0.0)
            XCTAssertLessThan(rtt, 500.0)
        }

        // Subsequent SenderMachine `.state` (mute toggle) must carry a strictly higher wire seq than all pings!
        let maxPingSeq = repliedPings.max() ?? 0
        runner.sendSync(.mute(true))
        let stateSentAfterPing = await waitUntil {
            link.sentControls.contains { ctrl in
                if case let .state(seq, _, _, muted) = ctrl {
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
        let t0 = DispatchTime.now().uptimeNanoseconds
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: false)
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: true)
        observer.refresh(settings: CaptureSettings(), machineCaptureState: .running, muted: false)
        _ = observer.isSessionActive
        _ = observer.statusText
        _ = observer.formattedLevelDBFS
        let refreshElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(refreshElapsedMs, 50.0, "Opening/refreshing diagnostics must never block MainActor behind suspended capture backend")
        XCTAssertEqual(suspendedSource.requestCount, 1, "In-flight async read must coalesce bursts")

        // Dismiss diagnostics AND tap Stop while backend is STILL suspended: BOTH must remain responsive!
        let t1 = DispatchTime.now().uptimeNanoseconds
        observer.detach()
        runner.send(.stop)
        let actionElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1_000_000.0
        XCTAssertLessThan(actionElapsedMs, 50.0, "Dismissing diagnostics and sending Stop must remain responsive while capture backend is suspended")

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
            onDismissRequested: {}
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
            onDismissRequested: {}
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
            onDismissRequested: {}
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
        let autoRecoveredB = await waitUntilMain(timeoutSeconds: 2.0) {
            controller.currentPeer?.revision == peerB.revision
        }
        XCTAssertTrue(autoRecoveredB, "Controller must automatically recover peerB metadata once Keychain reads succeed")

        // Open sheet must transition to .paired(macName: "Mac-B", ...) automatically once recovered!
        let sheetUpdatedToPaired = await waitUntilMain(timeoutSeconds: 1.0) {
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
            onDismissRequested: {}
        )
        defer { controller.shutdown() }

        controller.loadInitialCredential()
        let sawStoreError = await waitUntil { runner.currentSnapshot().storeErrorMessage != nil }
        XCTAssertTrue(sawStoreError)
        XCTAssertNil(controller.currentPeer)
        XCTAssertNil(runner.currentSnapshot().machine.state.revision)

        // Keychain becomes readable: automatic retry must recover BOTH currentPeer and machine revision!
        store.setFailLoads(false)
        let recovered = await waitUntilMain(timeoutSeconds: 2.0) {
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
        let recoveredSheet = await waitUntilMain(timeoutSeconds: 2.0) {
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
        let recoveredC = await waitUntilMain(timeoutSeconds: 2.0) {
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
        let autoRecovered = await waitUntilMain(timeoutSeconds: 2.0) {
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

        let recoveringB2 = await waitUntilMain(timeoutSeconds: 2.0) {
            controller.needsMetadataRecovery && controller.currentPeer == nil
        }
        XCTAssertTrue(recoveringB2)

        store.setFailLoads(false)
        let recoveredB2 = await waitUntilMain(timeoutSeconds: 2.0) {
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
        let confirmedC = await waitUntilMain(timeoutSeconds: 2.0) {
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
                _ = await waitUntil(timeoutSeconds: 0.5) { !alarms.activeAlarms.isEmpty || !runner.currentSnapshot().machine.state.wanted }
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
}
