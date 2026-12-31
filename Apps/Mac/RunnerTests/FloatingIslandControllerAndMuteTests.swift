// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import MicLinkCore
import MicLinkRTC
@testable import MicLinkSignaling
import os
import XCTest

// MARK: - Minimal Fakes for ReceiverEffectRunner Tests

private final class IslandTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentMs: UInt64
    init(startMs: UInt64 = 1_000) { self.currentMs = startMs }
    func nowMs() -> UInt64 { lock.withLock { currentMs } }
    func advance(by ms: UInt64) { lock.withLock { currentMs += ms } }
    func set(_ ms: UInt64) { lock.withLock { currentMs = ms } }
}

private final class IslandTestAlarmScheduler: AlarmScheduling, @unchecked Sendable {
    struct Entry {
        let scheduled: ScheduledAlarm
        let onWake: @Sendable () -> Void
    }
    private let lock = NSLock()
    private var entries: [ScheduledAlarm: Entry] = [:]

    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {
        let key = ScheduledAlarm(epoch: epoch, alarm: alarm)
        lock.withLock { entries[key] = Entry(scheduled: key, onWake: onWake) }
    }

    func cancel(epoch: UInt64, alarm: Alarm) {
        let key = ScheduledAlarm(epoch: epoch, alarm: alarm)
        lock.withLock { _ = entries.removeValue(forKey: key) }
    }

    func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm] {
        lock.withLock {
            let due = entries.keys.filter { $0.alarm.dueMs <= nowMs }.sorted {
                if $0.alarm.dueMs != $1.alarm.dueMs { return $0.alarm.dueMs < $1.alarm.dueMs }
                return $0.alarm.token < $1.alarm.token
            }
            for k in due { entries.removeValue(forKey: k) }
            return due
        }
    }

    func fire(_ kind: TimerKind, link: UUID? = nil, clock: IslandTestClock) -> Bool {
        let match: Entry? = lock.withLock {
            guard let k = entries.keys.first(where: { $0.alarm.kind == kind && $0.alarm.link == link }) else { return nil }
            return entries[k]
        }
        guard let match else { return false }
        if clock.nowMs() < match.scheduled.alarm.dueMs {
            clock.set(match.scheduled.alarm.dueMs)
        }
        match.onWake()
        return true
    }

    func cancelAll() { lock.withLock { entries.removeAll() } }
}

private final class IslandTestSignaling: ReceiverSignalingDriving, @unchecked Sendable {
    let activeRevision: UUID
    init(activeRevision: UUID) { self.activeRevision = activeRevision }
    func reconcile(token: UInt64, port: UInt16?, activeLinkBoundaries: [UUID: LinkBoundary]) async {}
    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        commit: @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> Result<Void, SignalFailure> {
        let ctx = AnswerCommitContext(
            exchangeID: UUID(),
            linkID: linkID,
            ticket: ticket,
            session: session,
            revision: activeRevision,
            boundary: LinkBoundary(local: "100.64.10.1", remote: "100.64.10.19", index: 11)
        )
        let decision = commit(ctx)
        switch decision {
        case .commit: return .success(())
        case .refuse(_, let failure): return .failure(failure)
        }
    }
    func reject(linkID: UUID, ticket: UUID, session: UUID, reply: NonAnswerReply) async -> Result<Void, SignalFailure> { .success(()) }
    func cancelAllPairing() async {}
}

private final class IslandTestRTCLink: ReceiverRTCLinkHandle, @unchecked Sendable {
    let id: UUID
    let boundary: LinkBoundary
    private let lock = NSLock()
    var onEvent: (@Sendable (LinkEvent) -> Void)?
    var lastStatistics: RTCStatisticsSnapshot?
    var lastNegotiatedCodec: NegotiatedAudioCodec?
    var receivedAudioPackets: UInt64 = 0
    private var _sentControls: [Control] = []
    var sentControlsSnapshot: [Control] { lock.withLock { _sentControls } }

    init(id: UUID, boundary: LinkBoundary) {
        self.id = id
        self.boundary = boundary
    }

    func acceptOfferAndPrepareAnswer(_ offerData: Data) async -> Result<Data, SignalFailure> {
        .success(Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8))
    }

    func sendControl(_ control: Control) -> Bool {
        lock.withLock { _sentControls.append(control) }
        return true
    }

    func recheckBoundary() {}
    func close(reason: SignalFailure) {}
    func emit(_ event: LinkEvent) { lock.withLock { onEvent }?(event) }
}

private final class IslandTestRTCLinkFactory: ReceiverRTCLinkCreating, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var links: [IslandTestRTCLink] = []
    func makeReceiverLink(id: UUID, boundary: LinkBoundary) throws -> any ReceiverRTCLinkHandle {
        let l = IslandTestRTCLink(id: id, boundary: boundary)
        lock.withLock { links.append(l) }
        return l
    }
    func link(for id: UUID) -> IslandTestRTCLink? { lock.withLock { links.first { $0.id == id } } }
}

private final class IslandTestRouter: ReceiverPlayoutRouting, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var routedID: UUID?
    var activeRouteCount: Int { lock.withLock { routedID == nil ? 0 : 1 } }
    func route(to link: (any ReceiverRTCLinkHandle)?) -> RouteResult {
        lock.withLock {
            routedID = link?.id
            return link == nil ? .cleared : .switched
        }
    }
}

private final class IslandTestOutput: ReceiverOutputDriving, @unchecked Sendable {
    private let lock = NSLock()
    var onState: (@Sendable (UInt64, OutputState) -> Void)?
    var onDeviceReturned: (@Sendable () -> Void)?
    private var _levelDBFS: Float = -18.0
    var levelDBFS: Float {
        get { lock.withLock { _levelDBFS } }
        set { lock.withLock { _levelDBFS = newValue } }
    }
    func setRunning(_ running: Bool, token: UInt64) {
        onState?(token, running ? .running : .stopped)
    }
}

/// Fake `LoopbackOutput` simulating an in-flight AUHAL audio render callback completing inside
/// `replacePull(nil)` just before reader quiescence returns.
private final class InFlightCallbackLoopbackOutput: LoopbackOutput, @unchecked Sendable {
    var levelDBFS: Float = -120.0
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
    var onState: (@Sendable (UInt64, OutputState) -> Void)?
    private var currentPull: PlayoutPull?
    private let format = PCMFormat(sampleRate: 48_000, channels: 2)

    func replacePull(_ pull: PlayoutPull?) {
        if pull == nil, let oldPull = currentPull {
            // Simulate an already-running AUHAL callback writing loud non-silent samples
            // right before `BlackHoleOutput.replacePull(nil)` achieves reader quiescence!
            var loud = [Int16](repeating: 10_000, count: 480 * 2)
            loud.withUnsafeMutableBufferPointer { buf in
                oldPull(buf.baseAddress!, 480, format)
            }
        }
        currentPull = pull
    }

    func setRunning(_ running: Bool, token: UInt64) {
        let timing = StreamTiming(format, buffer: 480, latency: 0.01)
        if running {
            onStreamEvent?(.willStart(timing, onDevice: true))
            onState?(token, .running)
        } else {
            onStreamEvent?(.willStop)
            onState?(token, .stopped)
        }
    }
}

/// Controllable deterministic wave ticker for .4 zero-silence-redraw & zero-tick tests.
@MainActor
private final class FakeIslandWaveScheduler: IslandWaveScheduling {
    private(set) var isRunning: Bool = false
    private(set) var isLowRate: Bool = false
    private(set) var startCount: Int = 0
    private(set) var stopCount: Int = 0
    private var handler: (@MainActor () -> Void)?

    func start(lowRate: Bool, handler: @escaping @MainActor () -> Void) {
        self.isRunning = true
        self.isLowRate = lowRate
        self.handler = handler
        self.startCount += 1
    }

    func stop() {
        if isRunning {
            stopCount += 1
        }
        self.isRunning = false
        self.isLowRate = false
        self.handler = nil
    }

    func tick(count: Int = 1) {
        for _ in 0..<count {
            guard isRunning, let handler else { break }
            handler()
        }
    }
}

// MARK: - Tests

final class FloatingIslandControllerAndMuteTests: XCTestCase {
    private static let peerID = DeviceID(bytes: Array(UInt8(0x20)...UInt8(0x2F)))!
    private static let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.19", index: 11)
    private static let sampleSDP = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)

    private static func waitUntil(timeoutSeconds: TimeInterval = 15.0, _ pred: @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if pred() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return pred()
    }

    private func waitUntil(timeoutSeconds: TimeInterval = 15.0, _ pred: @Sendable () -> Bool) async -> Bool {
        await Self.waitUntil(timeoutSeconds: timeoutSeconds, pred)
    }

    private static func makeReceivingRunner(
        analyzer: OutputSampleAnalyzer? = nil,
        clock: IslandTestClock = IslandTestClock(startMs: 2_000),
        output: IslandTestOutput = IslandTestOutput()
    ) async throws -> (
        runner: ReceiverEffectRunner,
        clock: IslandTestClock,
        alarms: IslandTestAlarmScheduler,
        rtcLink: IslandTestRTCLink,
        output: IslandTestOutput,
        linkID: UUID
    ) {
        let rev = UUID()
        let alarms = IslandTestAlarmScheduler()
        let rtcFactory = IslandTestRTCLinkFactory()
        let runner = ReceiverEffectRunner(
            signaling: IslandTestSignaling(activeRevision: rev),
            rtcFactory: rtcFactory,
            router: IslandTestRouter(),
            output: output,
            clock: clock,
            alarmScheduler: alarms,
            analyzer: analyzer
        )

        runner.sendSync(.credential(active: rev))
        runner.sendSync(.boot(Timing.defaultPort))
        let listenToken = runner.currentSnapshot().machine.state.listenerToken
        runner.sendSync(
            .listener(
                token: listenToken,
                .listening(address: boundary.localAddress, index: boundary.localInterfaceIndex, port: Timing.defaultPort),
                invalidLinks: []
            )
        )

        let linkID = UUID()
        let ticket = UUID()
        runner.sendSync(.offer(id: linkID, ticket: ticket, peer: peerID, revision: rev, session: UUID(), boundary: boundary, sdp: sampleSDP))

        let committed = await waitUntil {
            runner.currentSnapshot().machine.state.staged?.committed == true
        }
        XCTAssertTrue(committed)
        let rtcLink = try XCTUnwrap(rtcFactory.link(for: linkID))

        rtcLink.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        rtcLink.emit(.channelOpen)
        let monitoring = await waitUntil { runner.currentSnapshot().machine.state.staged?.monitoring == true }
        XCTAssertTrue(monitoring)

        rtcLink.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        rtcLink.emit(.packets(5))
        let receiving = await waitUntil { runner.currentSnapshot().machine.state.active?.phase == .receiving }
        XCTAssertTrue(receiving)

        return (runner, clock, alarms, rtcLink, output, linkID)
    }

    private func makeReceivingRunner(
        analyzer: OutputSampleAnalyzer? = nil,
        clock: IslandTestClock = IslandTestClock(startMs: 2_000),
        output: IslandTestOutput = IslandTestOutput()
    ) async throws -> (
        runner: ReceiverEffectRunner,
        clock: IslandTestClock,
        alarms: IslandTestAlarmScheduler,
        rtcLink: IslandTestRTCLink,
        output: IslandTestOutput,
        linkID: UUID
    ) {
        try await Self.makeReceivingRunner(analyzer: analyzer, clock: clock, output: output)
    }

    // MARK: - 1. ReceiverEffectRunner Tests

    func testReceiverRunnerMuteConfirmTimeoutAndRaceWithIPadTap() async throws {
        let (runner, clock, alarms, rtcLink, output, linkID) = try await makeReceivingRunner()
        defer { runner.shutdown() }
        output.levelDBFS = -120.0

        // 1. Explicit Mute from Mac -> emits .muteRequest(id: 1, muted: true, muteRev: 0), stays unmuted while pending.
        runner.requestMute(ExplicitMuteRequest(desiredMuted: true, expectedLinkID: linkID, expectedMuteRevision: 0))
        let sentMute = await waitUntil {
            rtcLink.sentControlsSnapshot.contains {
                if case .muteRequest(_, id: 1, muted: true, muteRev: 0) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sentMute)
        let pendingSnap = runner.currentSnapshot()
        XCTAssertEqual(pendingSnap.machine.state.active?.muted, false)
        XCTAssertEqual(pendingSnap.machine.pendingMuteRequest?.desiredMuted, true)
        XCTAssertEqual(pendingSnap.machine.pendingMuteRequest?.baseMuteRevision, 0)

        let pendingModel = MacReceiverModel.from(
            receiver: pendingSnap.machine,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: pendingSnap.telemetry,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: pendingSnap.nowMs,
            muteStateUnknownOverride: pendingSnap.isMuteStateUnknown
        )
        XCTAssertTrue(pendingModel.muteControl.isPending)
        XCTAssertFalse(pendingModel.muteControl.isMuted)
        XCTAssertEqual(pendingModel.connection, .receiving(senderMuted: false))

        // 2. iPad confirms with state(muted: true, muteRev: 1) -> Mac updates and clears pending!
        clock.advance(by: 40)
        rtcLink.emit(.control(.state(seq: 2, ack: 1, capture: "running", muted: true, muteRev: 1)))
        let confirmed = await waitUntil {
            let m = runner.currentSnapshot().machine
            return m.state.active?.muted == true && m.state.active?.muteRevision == 1 && m.pendingMuteRequest == nil
        }
        XCTAssertTrue(confirmed)

        // 3. Race: Mac requests Unmute(id: 2, muted: false, muteRev: 1), iPad refuses after local unmute+mute
        //    and answers with current state(muted: true, muteRev: 3) -> Mac settles cleanly to Muted (iPad wins)!
        clock.advance(by: 40)
        runner.requestMute(ExplicitMuteRequest(desiredMuted: false, expectedLinkID: linkID, expectedMuteRevision: 1))
        let sentUnmute = await waitUntil {
            rtcLink.sentControlsSnapshot.contains {
                if case .muteRequest(_, id: 2, muted: false, muteRev: 1) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sentUnmute)

        rtcLink.emit(.control(.state(seq: 3, ack: 1, capture: "running", muted: true, muteRev: 3)))
        let iPadWon = await waitUntil {
            let m = runner.currentSnapshot().machine
            return m.state.active?.muted == true && m.state.active?.muteRevision == 3 && m.pendingMuteRequest == nil && m.lastMuteError == nil
        }
        XCTAssertTrue(iPadWon)
        XCTAssertFalse(runner.currentSnapshot().isMuteStateUnknown)

        // 4. Unconfirmed 3-second timeout enters Mute unknown WITHOUT breaking the link!
        runner.requestMute(ExplicitMuteRequest(desiredMuted: false, expectedLinkID: linkID, expectedMuteRevision: 3))
        let pendingAgain = await waitUntil { runner.currentSnapshot().machine.pendingMuteRequest?.requestID == 3 }
        XCTAssertTrue(pendingAgain)

        clock.advance(by: 1_000)
        rtcLink.emit(.packets(50))
        rtcLink.emit(.control(.state(seq: 4, ack: 1, capture: "running", muted: true, muteRev: 3)))
        _ = await waitUntil { runner.currentSnapshot().machine.state.active?.rx == 50 }

        clock.advance(by: 1_000)
        rtcLink.emit(.packets(100))
        rtcLink.emit(.control(.state(seq: 5, ack: 1, capture: "running", muted: true, muteRev: 3)))
        _ = await waitUntil { runner.currentSnapshot().machine.state.active?.rx == 100 }

        XCTAssertTrue(alarms.fire(.muteConfirm, link: linkID, clock: clock))
        let timedOut = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.machine.lastMuteError == .timedOut(desiredMuted: false) && snap.isMuteStateUnknown
        }
        XCTAssertTrue(timedOut)
        let afterTimeout = runner.currentSnapshot()
        XCTAssertEqual(afterTimeout.machine.state.active?.id, linkID)
        XCTAssertEqual(afterTimeout.machine.state.active?.phase, .receiving)
        XCTAssertTrue(afterTimeout.isMuteStateUnknown)

        // Fresh verified snapshot after timeout clears Mute unknown!
        clock.advance(by: 50)
        rtcLink.emit(.control(.state(seq: 6, ack: 1, capture: "running", muted: true, muteRev: 3)))
        let cleared = await waitUntil { !runner.currentSnapshot().isMuteStateUnknown }
        XCTAssertTrue(cleared)
    }

    // MARK: - Mac Press-Time Capture (Mouse-Down -> Remote Change -> Mouse-Up) & Runner Validation

    @MainActor
    func testMacPressTimeCaptureBetweenMouseDownAndMouseUpAndRunnerRevisionValidation() async throws {
        let (runner, clock, _, rtcLink, output, linkID) = try await Self.makeReceivingRunner()
        defer { runner.shutdown() }
        output.levelDBFS = -120.0

        let suiteName = "do.claude.skymic.tests.f2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var capturedRequests: [ExplicitMuteRequest] = []
        let controller = FloatingIslandController(
            levelProvider: { -18.0 },
            onRequestMute: { req in
                capturedRequests.append(req)
                runner.requestMute(req)
            },
            onOpenMenuBar: {},
            defaults: defaults,
            waveScheduler: FakeIslandWaveScheduler()
        )
        defer { controller.shutdown() }

        func projectModel(_ snap: ReceiverRunnerSnapshot) -> MacReceiverModel {
            MacReceiverModel.from(
                receiver: snap.machine,
                pairedDevice: ReceiverStateCatalog.pairedDevice,
                telemetry: snap.telemetry,
                microphonePermission: .granted,
                launchAtLogin: true,
                nowMs: snap.nowMs,
                muteStateUnknownOverride: snap.isMuteStateUnknown
            )
        }

        // Start expanded showing "Mute" (muted == false, muteRev == 0).
        controller.update(model: projectModel(runner.currentSnapshot()))
        controller.setExpanded(true, animated: false)
        let panel = try XCTUnwrap(controller.panel)
        let bounds = try XCTUnwrap(panel.contentView?.bounds)
        let mutePt = NSPoint(x: bounds.width * 0.35, y: bounds.height * 0.25)
        let now = ProcessInfo.processInfo.systemUptime

        // 1. User begins pressing the "Mute" button (mouseDown at muteRev=0, muted=false).
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: mutePt, modifierFlags: [], timestamp: now,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1.0
        ))
        panel.sendEvent(down)

        // 2. BEFORE mouseUp: iPad mutes locally (muted=true, muteRev=1) and Mac UI refreshes to show "Unmute"!
        clock.advance(by: 20)
        rtcLink.emit(.control(.state(seq: 2, ack: 1, capture: "running", muted: true, muteRev: 1)))
        let runnerMuted = await Self.waitUntil { runner.currentSnapshot().machine.state.active?.muted == true }
        XCTAssertTrue(runnerMuted)
        controller.update(model: projectModel(runner.currentSnapshot()))
        XCTAssertTrue(controller.viewState.model.muteControl.isMuted, "UI flipped to Unmute between mouseDown and mouseUp")

        // 3. User releases mouseUp: MUST submit the explicit MUTE captured at mouseDown (desiredMuted: true, rev: 0),
        //    NEVER "the opposite" (false / Unmute), and runner validation must NOT send any unmute!
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: mutePt, modifierFlags: [], timestamp: now + 0.02,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0.0
        ))
        panel.sendEvent(up)

        XCTAssertEqual(capturedRequests.count, 1)
        XCTAssertEqual(capturedRequests.first?.desiredMuted, true, "Button pressed while labeled Mute MUST emit desiredMuted=true")
        XCTAssertEqual(capturedRequests.first?.expectedLinkID, linkID)
        XCTAssertEqual(capturedRequests.first?.expectedMuteRevision, 0)

        // Fence runnerQueue: verify ZERO unmute requests were sent to iPad!
        _ = runner.currentSnapshot()
        let sentAnyUnmute = rtcLink.sentControlsSnapshot.contains {
            if case .muteRequest(_, _, muted: false, _) = $0 { return true }
            return false
        }
        XCTAssertFalse(sentAnyUnmute, "Pressing Mute during mouse-down/up race must NEVER send unmute")

        // 4. Stale Unmute captured with old revision (rev 1) when runner already saw rev 3 -> dropped on runnerQueue!
        clock.advance(by: 20)
        rtcLink.emit(.control(.state(seq: 3, ack: 1, capture: "running", muted: true, muteRev: 3)))
        let rev3 = await Self.waitUntil { runner.currentSnapshot().machine.state.active?.muteRevision == 3 }
        XCTAssertTrue(rev3)
        let countBefore = rtcLink.sentControlsSnapshot.count
        runner.requestMute(ExplicitMuteRequest(desiredMuted: false, expectedLinkID: linkID, expectedMuteRevision: 1))
        runner.requestMute(ExplicitMuteRequest(desiredMuted: false, expectedLinkID: UUID(), expectedMuteRevision: 3))
        _ = runner.currentSnapshot()
        XCTAssertEqual(rtcLink.sentControlsSnapshot.count, countBefore, "Runner queue must reject stale revision and wrong linkID")
    }

    // MARK: - Never Say Muted While Sound Arrives > 250 ms (Real OutputSampleAnalyzer)

    func testNeverSaysMutedWhileSoundArrivesLongerThan250ms() async throws {
        let clock = IslandTestClock(startMs: 5_000)
        let analyzer = OutputSampleAnalyzer(clock: clock)
        analyzer.setOnDevice(true, sampleRate: 48_000)
        let output = IslandTestOutput()
        output.levelDBFS = -120.0

        let (runner, _, _, rtcLink, _, _) = try await makeReceivingRunner(
            analyzer: analyzer,
            clock: clock,
            output: output
        )
        defer { runner.shutdown() }

        let format = PCMFormat(sampleRate: 48_000, channels: 2)
        let loudSamples = [Int16](repeating: 8_000, count: 480 * 2) // ~ -12 dBFS
        let silentSamples = [Int16](repeating: 0, count: 480 * 2)

        func feed(_ samples: [Int16]) {
            samples.withUnsafeBufferPointer { buf in
                analyzer.recordOnAudioThread(samples: buf.baseAddress!, frames: 480, format: format)
            }
        }

        // Confirm Muted at t = 5_050 while pipeline audio is still draining.
        clock.set(5_050)
        feed(loudSamples)
        rtcLink.emit(.control(.state(seq: 2, ack: 1, capture: "running", muted: true, muteRev: 1)))
        let confirmedMuted = await waitUntil { runner.currentSnapshot().machine.state.active?.muted == true }
        XCTAssertTrue(confirmedMuted)

        // At +200 ms (< 250 ms normal pipeline delay): MUST still display Muted (no premature flicker)!
        clock.set(5_250)
        feed(loudSamples)
        let snap200 = runner.currentSnapshot()
        XCTAssertFalse(snap200.isMuteStateUnknown, "Normal pipeline delay <= 200 ms must stay Muted")

        // At +260 ms (> 250 ms limit): sound STILL arriving -> MUST switch to Mute unknown and expose real level!
        clock.set(5_310)
        feed(loudSamples)
        let snap260 = runner.currentSnapshot()
        XCTAssertTrue(snap260.isMuteStateUnknown, "Must NEVER say Muted when sound arrives longer than 250 ms")
        XCTAssertNotNil(snap260.telemetry.levelDBFS, "Telemetry level must remain active while Mute unknown")
        let model260 = MacReceiverModel.from(
            receiver: snap260.machine,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: snap260.telemetry,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: snap260.nowMs,
            muteStateUnknownOverride: snap260.isMuteStateUnknown
        )
        XCTAssertEqual(model260.iconState, .muteUnknown)
        XCTAssertEqual(model260.connectionStateTitle, "Mute unknown")
        XCTAssertTrue(model260.showsLiveAudioLevel)
        let island260 = IslandModel.from(model260)
        XCTAssertEqual(island260.visualState, .muteUnknown)
        XCTAssertTrue(island260.showsLiveWaves)
        XCTAssertTrue(model260.muteControl.explicitRequest.desiredMuted, "Mute unknown must offer explicit Mute")

        // Pressing Mute during audio-contradiction Mute unknown MUST emit `.muteRequest(muted: true)`
        // even though `machine.state.active.muted == true` and `!machine.isMuteStateUnknown(at:)`!
        XCTAssertEqual(snap260.machine.state.active?.muted, true)
        XCTAssertFalse(snap260.machine.isMuteStateUnknown(at: snap260.nowMs))
        runner.requestMute(model260.muteControl.explicitRequest)
        let emittedContradictionMute = await waitUntil {
            rtcLink.sentControlsSnapshot.contains {
                if case .muteRequest(_, id: 1, muted: true, muteRev: 1) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(emittedContradictionMute, "Pressing Mute during audio-contradiction Mute unknown must send .muteRequest(muted: true)")
        // Duplicate press while pending must still be suppressed.
        let countAfterFirst = rtcLink.sentControlsSnapshot.count
        runner.requestMute(model260.muteControl.explicitRequest)
        _ = runner.currentSnapshot()
        XCTAssertEqual(rtcLink.sentControlsSnapshot.count, countAfterFirst, "Duplicate pending mute must remain suppressed")

        // Brief pause in speech without a newer verified snapshot MUST stay Mute unknown!
        clock.set(5_500)
        analyzer.resetLevelToSilence()
        feed(silentSamples)
        let snapPaused = runner.currentSnapshot()
        XCTAssertTrue(snapPaused.isMuteStateUnknown, "Contradicted muted snapshot must stay Mute unknown until fresh snapshot")

        // An unrelated `ping` advances `active.seen` without supplying a new verified state
        // and MUST NOT clear the audio-contradiction warning!
        clock.set(5_550)
        rtcLink.emit(.control(.ping(seq: 3, ns: 42_000)))
        let pongSent = await waitUntil {
            rtcLink.sentControlsSnapshot.contains {
                if case .pong(_, ns: 42_000) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(pongSent)
        let snapAfterPing = runner.currentSnapshot()
        XCTAssertEqual(snapAfterPing.machine.state.active?.seen, 3)
        XCTAssertEqual(snapAfterPing.machine.activeLastVerifiedStateSeq, 2)
        XCTAssertTrue(snapAfterPing.isMuteStateUnknown, "Unrelated ping must NEVER clear audio-contradiction Mute unknown")

        // Fresh verified state(seq: 4, muted: true, muteRev: 2) while truly silent clears Mute unknown back to Muted!
        clock.set(5_600)
        rtcLink.emit(.control(.state(seq: 4, ack: 1, capture: "running", muted: true, muteRev: 2)))
        let recoveredMuted = await waitUntil {
            let s = runner.currentSnapshot()
            return s.machine.state.active?.muteRevision == 2 && !s.isMuteStateUnknown
        }
        XCTAssertTrue(recoveredMuted)
    }

    // MARK: - Mac Side Displays "Update SkyMic on both devices" When Old v1 Hello Arrives

    func testMacSideSurfacesUpdateSkyMicOnBothDevicesForOldV1Hello() async throws {
        let localMacID = DeviceID(bytes: Array(UInt8(0x30)...UInt8(0x3F)))!
        let peerIPadID = DeviceID(bytes: Array(UInt8(0x40)...UInt8(0x4F)))!
        let rev = UUID()
        let store = InMemoryPairingStore()
        try store.replaceLocal(PeerRecord(
            id: peerIPadID,
            revision: rev,
            name: "iPad Pro",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: nil
        )!)

        let clock = IslandTestClock(startMs: 1_000)
        let runner = ReceiverEffectRunner(
            signaling: IslandTestSignaling(activeRevision: rev),
            rtcFactory: IslandTestRTCLinkFactory(),
            router: IslandTestRouter(),
            output: IslandTestOutput(),
            clock: clock,
            alarmScheduler: IslandTestAlarmScheduler()
        )
        defer { runner.shutdown() }
        runner.sendSync(.credential(active: rev))
        runner.sendSync(.boot(Timing.defaultPort))

        let mismatchCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let executor = CoreCredentialExecutor(
            localID: localMacID,
            localName: "Mac",
            store: store,
            callbacks: CoreServerCallbacks(
                onVersionMismatch: {
                    mismatchCount.withLock { $0 += 1 }
                    runner.recordVersionMismatch()
                }
            )
        )

        // Admit a standalone session exchange so an old protocol v1 Hello enters CoreCredentialExecutor.
        let boundary = LinkBoundary(
            local: "100.64.10.1",
            remote: "100.64.10.19",
            index: 11
        )
        let exID = UUID()
        let token = await executor.openStandaloneExchangeForTesting(
            exchangeID: exID,
            kind: .session,
            boundary: boundary,
            closeConnection: {}
        )

        // Construct an actual old protocol v1 Hello frame (version byte 0x01)!
        var v1Body = Data([0x01])
        v1Body.append(contentsOf: peerIPadID.bytes)
        v1Body.append(Data(repeating: 0x77, count: 16))
        let v1HelloFrame = WireFrame(type: .hello, body: v1Body)

        let outcome = await executor.sessionHello(exchangeID: exID, token: token, frame: v1HelloFrame)
        if case .sendAndClose(let replyFrame) = outcome {
            let reject = try RejectPlainMessage.decode(replyFrame)
            XCTAssertEqual(reject.reason, PlainRejectReason.version)
        } else {
            return XCTFail("Expected sendAndClose(RejectPlain(.version)), got \(outcome)")
        }

        let surfaced = await waitUntil { runner.currentSnapshot().versionMismatch }
        XCTAssertTrue(surfaced)
        XCTAssertEqual(mismatchCount.withLock { $0 }, 1)

        let snap = runner.currentSnapshot()
        let model = MacReceiverModel.from(
            receiver: snap.machine,
            pairedDevice: ReceiverStateCatalog.pairedDeviceIdle,
            telemetry: snap.telemetry,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: snap.nowMs,
            versionMismatch: snap.versionMismatch
        )
        XCTAssertTrue(model.versionMismatch)
        XCTAssertEqual(model.versionMismatchNotice, "Update SkyMic on both devices")
        XCTAssertEqual(model.connectionStateSubtitle, "Update SkyMic on both devices")
        XCTAssertEqual(model.iconState, .attention)
    }

    // MARK: - Audio-Level Reset Must Happen AFTER Pull Quiescence

    func testAnalyzedLoopbackOutputResetsLevelAfterPullQuiescence() {
        let clock = IslandTestClock(startMs: 1_000)
        let analyzer = OutputSampleAnalyzer(clock: clock)
        let fakeInner = InFlightCallbackLoopbackOutput()
        let analyzed = AnalyzedLoopbackOutput(inner: fakeInner, analyzer: analyzer)

        analyzed.setRunning(true, token: 1)
        analyzed.replacePull { samples, frames, format in
            _ = (samples, frames, format)
        }

        // Calling replacePull(nil) triggers an in-flight loud callback inside fakeInner.replacePull(nil)
        // right before quiescence returns. Because inner.replacePull(nil) runs FIRST, the subsequent
        // analyzer.resetLevelToSilence() leaves fastLevelDBFS strictly at -120.0 (silence)!
        analyzed.replacePull(nil)
        XCTAssertEqual(analyzer.fastLevelDBFS, -120.0, "In-flight callback during replacePull(nil) must not overwrite silence reset")
        XCTAssertNil(analyzer.nonSilentAudioRunStartMs)
    }

    // MARK: - 6. NonActivatingIslandPanel, Rounded Mask & Window-Level Corner Pass-Through

    @MainActor
    func testNonActivatingPanelPropertiesRoundedMaskAndWindowLevelCornerPassthrough() throws {
        let suiteName = "do.claude.skymic.tests.corner.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = FloatingIslandController(
            levelProvider: { -20.0 },
            onRequestMute: { _ in },
            onOpenMenuBar: {},
            defaults: defaults,
            waveScheduler: FakeIslandWaveScheduler()
        )
        defer { controller.shutdown() }

        controller.update(model: ReceiverStateCatalog.receivingLive)
        controller.setExpanded(true, animated: false)

        let panel = try XCTUnwrap(controller.panel)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertEqual(panel.level, .statusBar)
        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor, .clear)

        let hosting = try XCTUnwrap(panel.contentView as? NonActivatingIslandHostingView<FloatingIslandView>)
        let shapeMask = try XCTUnwrap(hosting.layer?.mask as? CAShapeLayer, "Backing layer must carry rounded contour mask for alpha pass-through")
        let maskPath = try XCTUnwrap(shapeMask.path)

        // WindowServer alpha-0 click-through requires `isOpaque == false`, `backgroundColor == .clear`,
        // `ignoresMouseEvents == false` (never explicitly toggled!), and rounded alpha mask excluding all 4 corners.
        XCTAssertFalse(panel.ignoresMouseEvents)
        let centerPt = NSPoint(x: hosting.bounds.midX, y: hosting.bounds.midY)
        XCTAssertTrue(maskPath.contains(centerPt), "Center of island must be inside rounded mask")
        XCTAssertNotNil(hosting.hitTest(centerPt))

        let corners = [
            NSPoint(x: 1.0, y: 1.0),
            NSPoint(x: hosting.bounds.width - 1.0, y: 1.0),
            NSPoint(x: 1.0, y: hosting.bounds.height - 1.0),
            NSPoint(x: hosting.bounds.width - 1.0, y: hosting.bounds.height - 1.0),
        ]
        for corner in corners {
            XCTAssertFalse(maskPath.contains(corner), "Transparent corner \(corner) must sit outside rounded alpha mask")
            XCTAssertNil(hosting.hitTest(corner), "Transparent corner \(corner) must reject hitTest")
        }
    }

    // MARK: - 7. .4: Injectable Ticker Verifies Zero Silence Redraws & Zero Ticks When Hidden/Muted/Asleep

    @MainActor
    func testControllableTickerVerifiesZeroSilenceRedrawsAndZeroTicksWhenHiddenMutedAsleep() {
        let suiteName = "do.claude.skymic.tests.ticker.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let currentDBFS = OSAllocatedUnfairLock<Float>(initialState: -120.0)
        let fakeTicker = FakeIslandWaveScheduler()
        var muteRequests: [ExplicitMuteRequest] = []
        var menuCalls = 0

        let controller = FloatingIslandController(
            levelProvider: { currentDBFS.withLock { $0 } },
            onRequestMute: { muteRequests.append($0) },
            onOpenMenuBar: { menuCalls += 1 },
            defaults: defaults,
            waveScheduler: fakeTicker
        )
        defer { controller.shutdown() }

        // 1. Idle (hidden): ticker stopped -> 0 ticks, 0 redraws!
        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(fakeTicker.isRunning)
        fakeTicker.tick(count: 20)
        XCTAssertEqual(controller.waveTickCount, 0)
        XCTAssertEqual(controller.waveRedrawCount, 0)

        controller.update(model: ReceiverStateCatalog.waitingForDevice)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(fakeTicker.isRunning)

        // 2. Live session with real sound (-15 dBFS): ticker runs at 30 Hz (lowRate == false), redraws non-zero bars!
        currentDBFS.withLock { $0 = -15.0 }
        controller.update(model: ReceiverStateCatalog.receivingLive)
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(fakeTicker.isRunning)
        XCTAssertFalse(fakeTicker.isLowRate)

        fakeTicker.tick(count: 6)
        XCTAssertEqual(controller.waveTickCount, 6)
        XCTAssertGreaterThan(controller.waveRedrawCount, 0)
        XCTAssertGreaterThan(controller.viewState.waveBars[3], 0.4)

        // 3. Drop audio to sustained silence (-120 dBFS): decay to flat zero -> back off to lowRate -> 50 more silence ticks = ZERO redraws!
        currentDBFS.withLock { $0 = -120.0 }
        fakeTicker.tick(count: 35)
        XCTAssertEqual(controller.viewState.waveBars, Array(repeating: 0.0, count: IslandWaveEngine.barCount))
        XCTAssertTrue(fakeTicker.isLowRate, "Sustained silence must back off to low-rate atomic poll")

        let redrawsAfterFlat = controller.waveRedrawCount
        let ticksBeforeSustainedSilence = controller.waveTickCount
        fakeTicker.tick(count: 50)
        XCTAssertEqual(controller.waveTickCount, ticksBeforeSustainedSilence + 50, "Controllable ticker must actually advance 50 ticks")
        XCTAssertEqual(controller.waveRedrawCount, redrawsAfterFlat, "50 ticks of sustained silence must cause ZERO redraws")

        // 4. Muted: ticker MUST STOP completely -> 0 ticks!
        controller.update(model: ReceiverStateCatalog.receivingSenderMuted)
        XCTAssertFalse(fakeTicker.isRunning, "Wave ticker must stop completely while Muted")
        let ticksWhenMuted = controller.waveTickCount
        let redrawsWhenMuted = controller.waveRedrawCount
        fakeTicker.tick(count: 30)
        XCTAssertEqual(controller.waveTickCount, ticksWhenMuted, "Zero wave ticks while Muted")
        XCTAssertEqual(controller.waveRedrawCount, redrawsWhenMuted)

        // 5. Mute unknown: ticker MUST RUN so user sees real sound arriving!
        currentDBFS.withLock { $0 = -16.0 }
        controller.update(model: ReceiverStateCatalog.receivingMuteUnknown)
        XCTAssertTrue(fakeTicker.isRunning, "Wave ticker must run while Mute unknown")
        fakeTicker.tick(count: 4)
        XCTAssertGreaterThan(controller.viewState.waveBars[3], 0.4, "Mute unknown must display real arriving waves")

        // 6. Show island OFF (hidden): ticker MUST STOP -> 0 ticks!
        controller.setEnabled(false)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(fakeTicker.isRunning, "Wave ticker must stop when Show island is off")
        let ticksWhenHidden = controller.waveTickCount
        fakeTicker.tick(count: 20)
        XCTAssertEqual(controller.waveTickCount, ticksWhenHidden, "Zero wave ticks while hidden")

        // 7. Re-enable + Asleep: ticker MUST STOP -> 0 ticks!
        controller.setEnabled(true)
        XCTAssertTrue(controller.isPanelVisible)
        controller.update(model: ReceiverStateCatalog.asleep)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(fakeTicker.isRunning, "Wave ticker must stop when asleep")
        let ticksWhenAsleep = controller.waveTickCount
        fakeTicker.tick(count: 20)
        XCTAssertEqual(controller.waveTickCount, ticksWhenAsleep, "Zero wave ticks while asleep")

        // Verify expand/mute/menu/persistence callbacks still behave cleanly.
        controller.update(model: ReceiverStateCatalog.receivingLive)
        controller.setExpanded(true, animated: false)
        controller.triggerMuteAction()
        XCTAssertEqual(muteRequests.count, 1)
        XCTAssertEqual(muteRequests.first?.desiredMuted, true)
        controller.triggerOpenMenuBarAction()
        XCTAssertEqual(menuCalls, 1)
        XCTAssertFalse(controller.isExpanded)

        controller.setHorizontalRatio(0.75, persist: true)
        XCTAssertEqual(defaults.double(forKey: FloatingIslandController.horizontalRatioDefaultsKey), 0.75, accuracy: 0.001)
    }

    // MARK: - First-Click Expand, Mute, Menu Button & Owned Popover Preserve Text-Field Focus

    @MainActor
    func testFirstClickExpandMuteMenuButtonAndPopoverPreserveTextFieldFocus() throws {
        let suiteName = "do.claude.skymic.tests.island.click.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let popover = NonActivatingMenuPopoverController()
        defer { popover.shutdown() }

        var muteRequests: [ExplicitMuteRequest] = []
        let controller = FloatingIslandController(
            levelProvider: { -20.0 },
            onRequestMute: { muteRequests.append($0) },
            onOpenMenuBar: {
                popover.open(model: ReceiverStateCatalog.receivingLive, actions: .noop)
            },
            defaults: defaults,
            waveScheduler: FakeIslandWaveScheduler()
        )
        defer { controller.shutdown() }

        // Separate regular window with focused NSTextField.
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 80, y: 120, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let field = NSTextField(frame: NSRect(x: 16, y: 44, width: 280, height: 28))
        field.stringValue = "Focus"
        otherWindow.contentView?.addSubview(field)
        otherWindow.makeKeyAndOrderFront(nil)
        XCTAssertTrue(otherWindow.makeFirstResponder(field))
        defer { otherWindow.orderOut(nil) }

        controller.update(model: ReceiverStateCatalog.receivingLive)
        let panel = try XCTUnwrap(controller.panel)
        XCTAssertFalse(controller.isExpanded)

        func sendClick(to targetPanel: NSPanel, normX: CGFloat, normY: CGFloat) throws {
            let bounds = try XCTUnwrap(targetPanel.contentView?.bounds)
            let pt = NSPoint(x: bounds.width * normX, y: bounds.height * normY)
            let now = ProcessInfo.processInfo.systemUptime
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: pt, modifierFlags: [], timestamp: now,
                windowNumber: targetPanel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1.0
            ))
            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: pt, modifierFlags: [], timestamp: now + 0.01,
                windowNumber: targetPanel.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0.0
            ))
            targetPanel.sendEvent(down)
            targetPanel.sendEvent(up)
        }

        // 1. Click small pill centre -> expands without becoming key!
        try sendClick(to: panel, normX: 0.5, normY: 0.5)
        XCTAssertTrue(controller.isExpanded)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertNotNil(otherWindow.firstResponder)

        // 2. Click Mute button -> fires explicit request(desiredMuted: true)!
        try sendClick(to: panel, normX: 0.35, normY: 0.25)
        XCTAssertEqual(muteRequests.count, 1)
        XCTAssertEqual(muteRequests.first?.desiredMuted, true)
        XCTAssertTrue(controller.isExpanded)
        XCTAssertFalse(panel.isKeyWindow)

        // 3. Click Menu button (bottom-right 48x48 action area) -> opens owned non-activating popover without stealing focus!
        try sendClick(to: panel, normX: 0.88, normY: 0.25)
        XCTAssertFalse(controller.isExpanded, "Opening menu collapses island")
        XCTAssertTrue(popover.isVisible, "Menu button must open non-activating menu popover")
        let popoverPanel = try XCTUnwrap(popover.panel)
        XCTAssertFalse(popoverPanel.canBecomeKey, "Menu popover must never become key")
        XCTAssertFalse(popoverPanel.canBecomeMain, "Menu popover must never become main")
        XCTAssertFalse(popoverPanel.isKeyWindow, "Opening menu popover must not make it key window")
        XCTAssertNotNil(otherWindow.firstResponder, "Opening menu popover must preserve text field first responder")

        // 4. Clicking inside the open popover also never makes it key or steals focus!
        try sendClick(to: popoverPanel, normX: 0.5, normY: 0.5)
        XCTAssertFalse(popoverPanel.isKeyWindow)
        XCTAssertNotNil(otherWindow.firstResponder)
    }

    // MARK: - Clicking or Dragging Disabled / Pending Mute Button Must Not Collapse Island

    @MainActor
    func testClickingDisabledOrPendingMuteButtonDoesNotCollapseIsland() throws {
        let suiteName = "do.claude.skymic.tests.disabledclick.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var muteRequests: [ExplicitMuteRequest] = []
        let controller = FloatingIslandController(
            levelProvider: { -120.0 },
            onRequestMute: { muteRequests.append($0) },
            onOpenMenuBar: {},
            defaults: defaults,
            waveScheduler: FakeIslandWaveScheduler()
        )
        defer { controller.shutdown() }

        // 1. Disabled mute button (stalled connection: canToggle == false).
        controller.update(model: ReceiverStateCatalog.stalledMissingAudio)
        controller.setExpanded(true, animated: false)
        XCTAssertTrue(controller.isExpanded)
        XCTAssertFalse(controller.viewState.model.muteControl.canToggle)

        let panel = try XCTUnwrap(controller.panel)
        let bounds = try XCTUnwrap(panel.contentView?.bounds)
        let mutePt = NSPoint(x: bounds.width * 0.35, y: bounds.height * 0.25)
        let dragPt = NSPoint(x: bounds.width * 0.45, y: bounds.height * 0.25)
        let ratioBefore = controller.horizontalRatio
        let now = ProcessInfo.processInfo.systemUptime

        // Click disabled Mute button -> must stay expanded and send zero requests!
        panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: mutePt, modifierFlags: [], timestamp: now,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1.0
        )))
        panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: dragPt, modifierFlags: [], timestamp: now + 0.01,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1.0
        )))
        panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: mutePt, modifierFlags: [], timestamp: now + 0.02,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0.0
        )))

        XCTAssertTrue(controller.isExpanded, "Clicking disabled Mute button must NOT collapse island")
        XCTAssertTrue(muteRequests.isEmpty, "Clicking disabled Mute button must NOT emit any request")
        XCTAssertEqual(controller.horizontalRatio, ratioBefore, accuracy: 0.0001, "Dragging disabled Mute button must NOT drag island")

        // 2. Pending mute button (canToggle == true, isPending == true).
        let pendingModel = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            connection: .receiving(senderMuted: false),
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: AudioLinkTelemetry(levelDBFS: -20.0, roundTripMs: 12.0, jitterMs: 1.0, packetLossPercent: 0.0),
            muteControl: RemoteMuteControlState(
                isMuted: false,
                isPending: true,
                pendingDesiredMuted: true,
                canToggle: true
            )
        )
        controller.update(model: pendingModel)
        XCTAssertTrue(controller.isExpanded)
        XCTAssertTrue(controller.viewState.model.muteControl.isPending)

        panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: mutePt, modifierFlags: [], timestamp: now + 0.05,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 4, clickCount: 1, pressure: 1.0
        )))
        panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: mutePt, modifierFlags: [], timestamp: now + 0.06,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 5, clickCount: 1, pressure: 0.0
        )))
        XCTAssertTrue(controller.isExpanded, "Clicking pending Mute button must NOT collapse island")
        XCTAssertTrue(muteRequests.isEmpty, "Clicking pending Mute button must NOT emit any request")
    }

    // MARK: - Zero Unchanged Model Writes / Geometry Passes & Off-Main Contradiction Watch

    @MainActor
    func testUnchangedSnapshotsSkipModelWritesAndGeometryPasses() {
        let suiteName = "do.claude.skymic.tests.island.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fakeTicker = FakeIslandWaveScheduler()
        let controller = FloatingIslandController(
            levelProvider: { -120.0 },
            onRequestMute: { _ in },
            onOpenMenuBar: {},
            defaults: defaults,
            waveScheduler: fakeTicker
        )
        defer { controller.shutdown() }

        // Initial transition from idle -> live: 1 model assignment, 1 reposition measurement (not 2!).
        controller.update(model: ReceiverStateCatalog.receivingLive)
        XCTAssertTrue(controller.isPanelVisible)
        let assignmentsAfterShow = controller.modelAssignmentCount
        let measuresAfterShow = controller.repositionMeasureCount
        XCTAssertEqual(assignmentsAfterShow, 1)
        XCTAssertEqual(measuresAfterShow, 1, "Initial show must measure/reposition once, never twice")

        // Repeated identical snapshots (simulating telemetry/status refresh): ZERO model writes and ZERO geometry passes!
        for _ in 0..<20 {
            controller.update(model: ReceiverStateCatalog.receivingLive)
        }
        XCTAssertEqual(controller.modelAssignmentCount, assignmentsAfterShow, "Unchanged snapshots must perform zero model assignments")
        XCTAssertEqual(controller.repositionMeasureCount, measuresAfterShow, "Unchanged snapshots must perform zero geometry measurements")

        // Actual visual change (live -> muted): 1 model assignment and AT MOST 1 reposition measurement (never 2!).
        controller.update(model: ReceiverStateCatalog.receivingSenderMuted)
        XCTAssertEqual(controller.modelAssignmentCount, assignmentsAfterShow + 1)
        XCTAssertEqual(controller.repositionMeasureCount, measuresAfterShow + 1, "Single visual change must reposition at most once")

        // Repeated muted snapshots: ZERO model writes, ZERO geometry passes, wave ticker stopped!
        let mutedAssignments = controller.modelAssignmentCount
        let mutedMeasures = controller.repositionMeasureCount
        for _ in 0..<20 {
            controller.update(model: ReceiverStateCatalog.receivingSenderMuted)
        }
        XCTAssertEqual(controller.modelAssignmentCount, mutedAssignments)
        XCTAssertEqual(controller.repositionMeasureCount, mutedMeasures)
        XCTAssertFalse(fakeTicker.isRunning)
    }

    func testOffMainRunnerContradictionMonitorPublishesWithoutMainPolling() async throws {
        let clock = IslandTestClock(startMs: 10_000)
        let analyzer = OutputSampleAnalyzer(clock: clock)
        analyzer.setOnDevice(true, sampleRate: 48_000)
        let output = IslandTestOutput()
        output.levelDBFS = -120.0

        let rev = UUID()
        let alarms = IslandTestAlarmScheduler()
        let rtcFactory = IslandTestRTCLinkFactory()
        let runner = ReceiverEffectRunner(
            signaling: IslandTestSignaling(activeRevision: rev),
            rtcFactory: rtcFactory,
            router: IslandTestRouter(),
            output: output,
            clock: clock,
            alarmScheduler: alarms,
            analyzer: analyzer
        )
        defer { runner.shutdown() }

        let detectedAtMs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let publishedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        runner.setObserver { snap in
            publishedCount.withLock { $0 += 1 }
            if snap.isMuteStateUnknown {
                detectedAtMs.withLock { current in
                    if current == nil {
                        current = clock.nowMs()
                    }
                }
            }
        }

        runner.sendSync(.credential(active: rev))
        runner.sendSync(.boot(Timing.defaultPort))
        let listenToken = runner.currentSnapshot().machine.state.listenerToken
        runner.sendSync(
            .listener(
                token: listenToken,
                .listening(address: Self.boundary.localAddress, index: Self.boundary.localInterfaceIndex, port: Timing.defaultPort),
                invalidLinks: []
            )
        )
        let linkID = UUID()
        runner.sendSync(.offer(id: linkID, ticket: UUID(), peer: Self.peerID, revision: rev, session: UUID(), boundary: Self.boundary, sdp: Self.sampleSDP))
        let committed = await waitUntil { runner.currentSnapshot().machine.state.staged?.committed == true }
        XCTAssertTrue(committed)
        let rtcLink = try XCTUnwrap(rtcFactory.link(for: linkID))
        rtcLink.emit(.transport(iceConnected: true, dtlsConnected: true, selected: Self.boundary))
        rtcLink.emit(.channelOpen)
        _ = await waitUntil { runner.currentSnapshot().machine.state.staged?.monitoring == true }
        rtcLink.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: true, muteRev: 1)))
        rtcLink.emit(.packets(5))
        let confirmedMuted = await waitUntil { runner.currentSnapshot().machine.state.active?.phase == .receiving }
        XCTAssertTrue(confirmedMuted)

        // Feed continuous 10 ms silent buffers for 220 ms of virtual clock time and verify multiple real
        // off-main monitor ticks publish ZERO spurious snapshots!
        let format = PCMFormat(sampleRate: 48_000, channels: 2)
        let silentSamples = [Int16](repeating: 0, count: 480 * 2)
        let loudSamples = [Int16](repeating: 8_000, count: 480 * 2)

        let countAfterConfirm = publishedCount.withLock { $0 }
        let ticksBeforeSilence = runner.debugMutedAudioMonitorTickCount
        for _ in 0..<22 {
            silentSamples.withUnsafeBufferPointer { buf in
                analyzer.recordOnAudioThread(samples: buf.baseAddress!, frames: 480, format: format)
            }
            clock.advance(by: 10)
        }
        let silentTicksRan = await waitUntil(timeoutSeconds: 15.0) {
            runner.debugMutedAudioMonitorTickCount >= ticksBeforeSilence + 2
        }
        XCTAssertTrue(silentTicksRan, "Off-main contradiction monitor timer must tick while muted")
        XCTAssertEqual(publishedCount.withLock { $0 }, countAfterConfirm, "Silent muted monitor must publish zero snapshots")
        XCTAssertNil(detectedAtMs.withLock { $0 })

        // Brief loud burst (80 ms virtual time, well below 250 ms grace) followed by silence until
        // OutputSampleAnalyzer clears its non-silent run start MUST NOT trigger contradiction!
        let ticksBeforeBurst = runner.debugMutedAudioMonitorTickCount
        for _ in 0..<8 {
            loudSamples.withUnsafeBufferPointer { buf in
                analyzer.recordOnAudioThread(samples: buf.baseAddress!, frames: 480, format: format)
            }
            clock.advance(by: 10)
        }
        let burstTickRan = await waitUntil(timeoutSeconds: 15.0) {
            runner.debugMutedAudioMonitorTickCount > ticksBeforeBurst
        }
        XCTAssertTrue(burstTickRan)
        XCTAssertNil(detectedAtMs.withLock { $0 }, "80 ms brief loud burst (<250 ms grace) must not trip contradiction")

        let silenceCleared = await waitUntil(timeoutSeconds: 15.0) {
            silentSamples.withUnsafeBufferPointer { buf in
                analyzer.recordOnAudioThread(samples: buf.baseAddress!, frames: 480, format: format)
            }
            return analyzer.nonSilentAudioRunStartMs == nil
        }
        XCTAssertTrue(silenceCleared, "Sustained silence after brief loud burst must reset nonSilentAudioRunStartMs")
        let ticksAfterClear = runner.debugMutedAudioMonitorTickCount
        let postClearTickRan = await waitUntil(timeoutSeconds: 15.0) {
            runner.debugMutedAudioMonitorTickCount > ticksAfterClear
        }
        XCTAssertTrue(postClearTickRan)
        XCTAssertNil(detectedAtMs.withLock { $0 }, "Brief <250 ms loud burst followed by silence must NOT trip contradiction")

        // Now continuously feed 10 ms loud buffers across the 250 ms grace boundary on the virtual clock
        // without ANY main-thread polling of runner.currentSnapshot().
        // 1) Up to 240 ms (< 250 ms grace): off-main monitor tick must NOT trigger yet.
        let audioStartMs = clock.nowMs()
        var totalFed = 0
        for _ in 0..<24 {
            loudSamples.withUnsafeBufferPointer { buf in
                analyzer.recordOnAudioThread(samples: buf.baseAddress!, frames: 480, format: format)
            }
            totalFed += 1
            clock.advance(by: 10)
        }
        let ticksAt240 = runner.debugMutedAudioMonitorTickCount
        let preGraceTickRan = await waitUntil(timeoutSeconds: 15.0) {
            runner.debugMutedAudioMonitorTickCount > ticksAt240
        }
        XCTAssertTrue(preGraceTickRan)
        XCTAssertNil(
            detectedAtMs.withLock { $0 },
            "Contradiction must not trigger before the 250 ms muted-audio grace period (at 240 ms)"
        )

        // 2) Cross 250 ms grace and wait purely for the off-main runnerQueue timer to publish.
        clock.advance(by: 10)
        loudSamples.withUnsafeBufferPointer { buf in
            analyzer.recordOnAudioThread(samples: buf.baseAddress!, frames: 480, format: format)
        }
        totalFed += 1

        let detectedOffMain = await waitUntil(timeoutSeconds: 15.0) {
            detectedAtMs.withLock { $0 != nil }
        }
        XCTAssertTrue(detectedOffMain, "Runner queue monitor must detect continuous >250 ms muted audio contradiction without main polling")

        let observedMs = try XCTUnwrap(detectedAtMs.withLock { $0 })
        let elapsedMs = observedMs >= audioStartMs ? (observedMs - audioStartMs) : 0
        XCTAssertGreaterThanOrEqual(totalFed, 15, "Test must feed continuous 10 ms audio buffers across the 250 ms grace window (fed=\(totalFed))")
        XCTAssertGreaterThanOrEqual(
            elapsedMs,
            Timing.receiverMutedAudioGraceMs,
            "Contradiction must not trigger before the 250 ms muted-audio grace period (elapsed=\(elapsedMs) ms)"
        )
        XCTAssertLessThanOrEqual(
            elapsedMs,
            500,
            "Continuous muted-audio contradiction must publish promptly after 250 ms grace (elapsed=\(elapsedMs) ms)"
        )
    }

    // MARK: - Cross-Branch: Live Activity Mute Updates Visible Mac Island & Menu Together

    @MainActor
    func testLiveActivityWireStateMuteUpdatesVisibleMacFloatingIslandAndMenuSameState() async throws {
        let rev = UUID()
        let clock = IslandTestClock(startMs: 100_000)
        let signaling = IslandTestSignaling(activeRevision: rev)
        let rtcFactory = IslandTestRTCLinkFactory()
        let router = IslandTestRouter()
        let output = IslandTestOutput()
        let analyzer = OutputSampleAnalyzer(clock: clock)

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: IslandTestAlarmScheduler(),
            analyzer: analyzer
        )
        defer { runner.shutdown() }

        let suiteName = "do.claude.skymic.tests.crossbranch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let waveScheduler = FakeIslandWaveScheduler()
        let island = FloatingIslandController(
            levelProvider: { -18.0 },
            onRequestMute: { req in runner.requestMute(req) },
            onOpenMenuBar: {},
            defaults: defaults,
            initialEnabled: true,
            waveScheduler: waveScheduler
        )
        defer { island.shutdown() }

        let paired = PairedDeviceSummary(revision: rev, name: "iPad Pro", remoteAddress: "100.64.10.1")
        var latestMenuModel = MacReceiverModel()
        let applySnap: @MainActor (ReceiverRunnerSnapshot) -> Void = { snap in
            let next = MacReceiverModel.from(
                receiver: snap.machine,
                pairedDevice: paired,
                telemetry: snap.telemetry,
                microphonePermission: .granted,
                launchAtLogin: false,
                showIsland: true,
                outputDeviceName: "SkyMic",
                nowMs: clock.nowMs(),
                muteStateUnknownOverride: snap.isMuteStateUnknown,
                versionMismatch: snap.versionMismatch
            )
            latestMenuModel = next
            island.update(model: next)
        }

        runner.setObserver { snap in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { applySnap(snap) }
            }
        }

        runner.sendSync(.credential(active: rev))
        runner.sendSync(.boot(47_611))
        let listenerToken = runner.currentSnapshot().machine.state.listenerToken
        runner.sendSync(.listener(token: listenerToken, .listening(address: "100.64.10.1", index: 11, port: 47_611), invalidLinks: []))
        let listening = await Self.waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }
        XCTAssertTrue(listening)

        let linkID = UUID()
        runner.sendSync(.offer(id: linkID, ticket: UUID(), peer: Self.peerID, revision: rev, session: UUID(), boundary: Self.boundary, sdp: Self.sampleSDP))
        let committed = await Self.waitUntil { runner.currentSnapshot().machine.state.staged?.committed == true }
        XCTAssertTrue(committed)
        let rtcLink = try XCTUnwrap(rtcFactory.link(for: linkID))
        rtcLink.emit(.transport(iceConnected: true, dtlsConnected: true, selected: Self.boundary))
        rtcLink.emit(.channelOpen)
        _ = await Self.waitUntil { runner.currentSnapshot().machine.state.staged?.monitoring == true }
        rtcLink.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        rtcLink.emit(.packets(5))

        let waitUntilMain: @MainActor (Double, @MainActor () -> Bool) async -> Bool = { timeout, predicate in
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return predicate()
        }

        let liveVisible = await waitUntilMain(15.0) {
            island.viewState.model.isVisible
                && island.viewState.model.visualState == .live(impaired: false)
                && latestMenuModel.iconState == .receiving
        }
        XCTAssertTrue(liveVisible, "Mac island and menu must both show live state before Live Activity mute")
        XCTAssertTrue(island.viewState.model.showsLiveWaves)

        // Wire state frame emitted when the user taps Mute in the iPad Live Activity (muteRev advances 0 -> 1).
        clock.advance(by: 50)
        rtcLink.emit(.control(.state(seq: 2, ack: 1, capture: "running", muted: true, muteRev: 1)))

        let mutedOnIslandAndMenu = await waitUntilMain(15.0) {
            island.viewState.model.visualState == .muted
                && latestMenuModel.iconState == .senderMuted
        }
        XCTAssertTrue(mutedOnIslandAndMenu, "Live Activity mute must update both visible Mac island and menu from same state")

        // Island and menu agree on every field.
        XCTAssertEqual(island.viewState.model.compactWord, "Muted")
        XCTAssertFalse(island.viewState.model.showsLiveWaves)
        XCTAssertEqual(island.viewState.model.muteControl.isMuted, true)
        XCTAssertEqual(island.viewState.model.muteControl.muteRevision, 1)
        XCTAssertEqual(latestMenuModel.connectionStateTitle, "Muted on Device")
        XCTAssertEqual(latestMenuModel.statusBadgeText, "Muted")
        XCTAssertEqual(latestMenuModel.muteControl, island.viewState.model.muteControl)

        // Subsequent explicit Unmute from the visible Mac island carries the updated muteRev=1 (not 0).
        let unmuteReq = island.viewState.model.muteControl.explicitRequest
        XCTAssertFalse(unmuteReq.desiredMuted)
        XCTAssertEqual(unmuteReq.expectedMuteRevision, 1)
        runner.requestMute(unmuteReq)
        let sentUnmute = await Self.waitUntil {
            rtcLink.sentControlsSnapshot.contains {
                if case .muteRequest(_, _, muted: false, muteRev: 1) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sentUnmute, "Mac island unmute after Live Activity mute must send muteRev=1")
    }

    // MARK: - 10. Slice r04c Fix 1: Unmute Disabled When Capture Paused or Output Missing + Table Match

    @MainActor
    func testMacUnmuteDisabledWhenCapturePausedOrOutputUnavailableAndReenablesWhenCauseEnds() async throws {
        let clock = IslandTestClock(startMs: 40_000)
        let analyzer = OutputSampleAnalyzer(clock: clock)
        let output = IslandTestOutput()
        output.levelDBFS = -120.0
        let (runner, _, _, rtcLink, _, _) = try await Self.makeReceivingRunner(
            analyzer: analyzer,
            clock: clock,
            output: output
        )
        defer { runner.shutdown() }

        let suiteName = "do.claude.skymic.tests.r04c.fix1.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let island = FloatingIslandController(
            levelProvider: { -18.0 },
            onRequestMute: { req in runner.requestMute(req) },
            onOpenMenuBar: {},
            defaults: defaults,
            initialEnabled: true,
            waveScheduler: FakeIslandWaveScheduler()
        )
        defer { island.shutdown() }

        let paired = ReceiverStateCatalog.pairedDevice
        var latestMenuModel = MacReceiverModel()
        let applySnap: @MainActor (ReceiverRunnerSnapshot) -> Void = { snap in
            let next = MacReceiverModel.from(
                receiver: snap.machine,
                pairedDevice: paired,
                telemetry: snap.telemetry,
                microphonePermission: .granted,
                launchAtLogin: false,
                showIsland: true,
                outputDeviceName: "SkyMic",
                nowMs: clock.nowMs(),
                muteStateUnknownOverride: snap.isMuteStateUnknown,
                versionMismatch: snap.versionMismatch
            )
            latestMenuModel = next
            island.update(model: next)
        }
        runner.setObserver { snap in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { applySnap(snap) }
            }
        }
        let waitUntilMain: @MainActor (Double, @MainActor () -> Bool) async -> Bool = { timeout, predicate in
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return predicate()
        }

        // 1. Live & muted -> Unmute enabled on island and menu model.
        clock.advance(by: 20)
        rtcLink.emit(.control(.state(seq: 2, ack: 1, capture: "running", muted: true, muteRev: 1)))
        let mutedLive = await waitUntilMain(15.0) {
            island.viewState.model.muteControl.isMuted
                && island.viewState.model.muteControl.canToggle
                && latestMenuModel.muteControl == island.viewState.model.muteControl
        }
        XCTAssertTrue(mutedLive)
        XCTAssertFalse(island.viewState.model.muteControl.buttonTargetMuted)
        XCTAssertNil(island.viewState.model.muteControl.disabledReason)

        // 2. Capture paused and muted -> Unmute disabled automatically with true general text (no call/Siri claim).
        clock.advance(by: 20)
        rtcLink.emit(.control(.state(seq: 3, ack: 1, capture: "interrupted", muted: true, muteRev: 1)))
        let pausedMuted = await waitUntilMain(15.0) {
            !island.viewState.model.muteControl.canToggle
                && island.viewState.model.muteControl.isMuted
                && island.viewState.model.muteControl.disabledReason != nil
        }
        XCTAssertTrue(pausedMuted)
        XCTAssertFalse(island.viewState.model.muteControl.buttonTargetMuted)
        let pauseReason = try XCTUnwrap(island.viewState.model.muteControl.disabledReason)
        XCTAssertEqual(pauseReason, "Microphone is paused on device")
        XCTAssertFalse(pauseReason.localizedCaseInsensitiveContains("call"))
        XCTAssertFalse(pauseReason.localizedCaseInsensitiveContains("siri"))
        XCTAssertEqual(latestMenuModel.muteControl, island.viewState.model.muteControl)

        // Attempting to trigger Unmute while paused sends nothing and never enters Mute unknown.
        let countBeforePausedTap = rtcLink.sentControlsSnapshot.count
        island.triggerMuteAction()
        runner.requestMute(island.viewState.model.muteControl.explicitRequest)
        _ = runner.currentSnapshot()
        XCTAssertEqual(rtcLink.sentControlsSnapshot.count, countBeforePausedTap)
        XCTAssertNil(runner.currentSnapshot().machine.pendingMuteRequest)
        XCTAssertFalse(runner.currentSnapshot().isMuteStateUnknown)

        // 3. Cause ends (capture resumes + audio packet) -> Unmute re-enables automatically without any click!
        clock.advance(by: 20)
        rtcLink.emit(.control(.state(seq: 4, ack: 1, capture: "running", muted: true, muteRev: 1)))
        rtcLink.emit(.packets(25))
        let resumed = await waitUntilMain(15.0) {
            island.viewState.model.muteControl.canToggle
                && island.viewState.model.muteControl.isMuted
                && island.viewState.model.muteControl.disabledReason == nil
        }
        XCTAssertTrue(resumed, "Unmute must become available again automatically when pause ends")

        // 4. Output missing and muted -> Unmute disabled automatically with SkyMic output reason.
        clock.advance(by: 20)
        let outToken = runner.currentSnapshot().machine.state.outputToken
        runner.sendSync(.output(token: outToken, .deviceMissing))
        let outputMissingMuted = await waitUntilMain(15.0) {
            !island.viewState.model.muteControl.canToggle
                && island.viewState.model.visualState == .outputProblem
                && island.viewState.model.muteControl.disabledReason == "SkyMic output is not available"
        }
        XCTAssertTrue(outputMissingMuted)
        XCTAssertFalse(island.viewState.model.muteControl.buttonTargetMuted)
        XCTAssertEqual(latestMenuModel.muteControl, island.viewState.model.muteControl)

        let countBeforeMissingTap = rtcLink.sentControlsSnapshot.count
        island.triggerMuteAction()
        runner.requestMute(island.viewState.model.muteControl.explicitRequest)
        _ = runner.currentSnapshot()
        XCTAssertEqual(rtcLink.sentControlsSnapshot.count, countBeforeMissingTap)
        XCTAssertNil(runner.currentSnapshot().machine.pendingMuteRequest)

        // 5. While output is missing and device is unmuted, Mute STAYS enabled and works!
        clock.advance(by: 20)
        rtcLink.emit(.control(.state(seq: 5, ack: 1, capture: "running", muted: false, muteRev: 2)))
        let outputMissingUnmuted = await waitUntilMain(15.0) {
            island.viewState.model.muteControl.canToggle
                && !island.viewState.model.muteControl.isMuted
                && island.viewState.model.muteControl.buttonTargetMuted
        }
        XCTAssertTrue(outputMissingUnmuted, "Mute must stay available even when Mac output is missing")
        island.triggerMuteAction()
        let sentMuteWhileMissing = await Self.waitUntil {
            rtcLink.sentControlsSnapshot.contains {
                if case .muteRequest(_, _, muted: true, muteRev: 2) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sentMuteWhileMissing)
        // Confirm mute so device is muted at rev 3 with output still missing.
        clock.advance(by: 20)
        rtcLink.emit(.control(.state(seq: 6, ack: 1, capture: "running", muted: true, muteRev: 3)))
        let reMutedWhileMissing = await waitUntilMain(15.0) {
            !island.viewState.model.muteControl.canToggle && island.viewState.model.muteControl.isMuted
        }
        XCTAssertTrue(reMutedWhileMissing)

        // 6. Cause ends (output returns to .running) -> Unmute re-enables automatically without any click!
        clock.advance(by: 20)
        let latestOutToken = runner.currentSnapshot().machine.state.outputToken
        runner.sendSync(.output(token: latestOutToken, .running))
        let outputRestored = await waitUntilMain(15.0) {
            island.viewState.model.muteControl.canToggle
                && island.viewState.model.muteControl.isMuted
                && island.viewState.model.muteControl.disabledReason == nil
                && island.viewState.model.visualState == .muted
        }
        XCTAssertTrue(outputRestored, "Unmute must become available again automatically when output returns")

        island.triggerMuteAction()
        let sentUnmuteAfterReturn = await Self.waitUntil {
            rtcLink.sentControlsSnapshot.contains {
                if case .muteRequest(_, _, muted: false, muteRev: 3) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sentUnmuteAfterReturn)
    }

    func testMacMuteButtonEnabledMatchesRunnerAcceptanceAcrossStateTable() async throws {
        struct Row {
            let label: String
            let captureWire: String
            let muted: Bool
            let output: OutputState
            let muteUnknown: Bool
            let asleep: Bool
            let stallAudio: Bool
            let expectedEnabled: Bool
        }

        let rows: [Row] = [
            Row(label: "running-unmuted-ok", captureWire: "running", muted: false, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "running-muted-ok", captureWire: "running", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "interrupted-muted", captureWire: "interrupted", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "starting-muted", captureWire: "starting", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "recovering-muted", captureWire: "recovering", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "noInput-muted", captureWire: "noInputAvailable", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "covered-muted", captureWire: "microphoneCoveredOrMuted", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "needsForeground-muted", captureWire: "needsForeground", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "interrupted-unmuted", captureWire: "interrupted", muted: false, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "covered-unmuted", captureWire: "microphoneCoveredOrMuted", muted: false, output: .running, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "outputMissing-muted", captureWire: "running", muted: true, output: .deviceMissing, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "outputFailed-muted", captureWire: "running", muted: true, output: .failed("err"), muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "outputStarting-muted", captureWire: "running", muted: true, output: .starting, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "outputStopped-muted", captureWire: "running", muted: true, output: .stopped, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: false),
            Row(label: "outputMissing-unmuted", captureWire: "running", muted: false, output: .deviceMissing, muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "outputFailed-unmuted", captureWire: "running", muted: false, output: .failed("err"), muteUnknown: false, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "paused-muteUnknown-offersMute", captureWire: "interrupted", muted: true, output: .running, muteUnknown: true, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "outputMissing-muteUnknown-offersMute", captureWire: "running", muted: true, output: .deviceMissing, muteUnknown: true, asleep: false, stallAudio: false, expectedEnabled: true),
            Row(label: "stalled-muted", captureWire: "running", muted: true, output: .running, muteUnknown: false, asleep: false, stallAudio: true, expectedEnabled: false),
            Row(label: "asleep-muted", captureWire: "running", muted: true, output: .running, muteUnknown: false, asleep: true, stallAudio: false, expectedEnabled: false),
        ]

        for row in rows {
            let clock = IslandTestClock(startMs: 50_000)
            let (runner, _, alarms, rtcLink, output, linkID) = try await Self.makeReceivingRunner(clock: clock)
            defer { runner.shutdown() }
            output.levelDBFS = -120.0

            clock.advance(by: 20)
            rtcLink.emit(.control(.state(seq: 2, ack: 1, capture: row.captureWire, muted: row.muted, muteRev: 1)))
            let stateApplied = await Self.waitUntil {
                let active = runner.currentSnapshot().machine.state.active
                return active?.capture == row.captureWire && active?.muted == row.muted
            }
            XCTAssertTrue(stateApplied, "Failed to apply capture/muted for \(row.label)")

            if row.output != .running {
                let tok = runner.currentSnapshot().machine.state.outputToken
                runner.sendSync(.output(token: tok, row.output))
            }
            if row.stallAudio {
                XCTAssertTrue(alarms.fire(.audio, link: linkID, clock: clock))
                _ = await Self.waitUntil { runner.currentSnapshot().machine.state.active?.phase == .stalled }
            }
            if row.asleep {
                runner.sendSync(.sleep)
            }

            let snap = runner.currentSnapshot()
            let model = MacReceiverModel.from(
                receiver: snap.machine,
                pairedDevice: ReceiverStateCatalog.pairedDevice,
                telemetry: snap.telemetry,
                microphonePermission: .granted,
                launchAtLogin: false,
                outputDeviceName: "SkyMic",
                nowMs: snap.nowMs,
                muteStateUnknownOverride: row.muteUnknown || snap.isMuteStateUnknown
            )
            let ctrl = model.muteControl
            XCTAssertEqual(ctrl.canToggle, row.expectedEnabled, "Unexpected button enabled for \(row.label)")
            if !ctrl.canToggle {
                XCTAssertFalse((ctrl.disabledReason ?? "").isEmpty, "Disabled state \(row.label) must expose a reason")
            } else {
                XCTAssertNil(ctrl.disabledReason, "Enabled state \(row.label) must have nil disabledReason")
            }

            // Prove exact equivalence against the REAL runner acceptance!
            let muteRequestsBefore = rtcLink.sentControlsSnapshot.filter {
                if case .muteRequest = $0 { return true }; return false
            }.count
            runner.requestMute(ctrl.explicitRequest)
            _ = runner.currentSnapshot() // fence runnerQueue
            let muteRequestsAfter = rtcLink.sentControlsSnapshot.filter {
                if case .muteRequest = $0 { return true }; return false
            }.count
            let runnerAccepted = (muteRequestsAfter == muteRequestsBefore + 1)
            XCTAssertEqual(
                ctrl.canToggle,
                runnerAccepted,
                "Row \(row.label): button enabled (\(ctrl.canToggle)) MUST equal runner accepts (\(runnerAccepted))"
            )
        }
    }
}
