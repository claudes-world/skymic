// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os
import XCTest

// MARK: - Deterministic Fakes for ReceiverEffectRunner

private final class FakeReceiverClock: ReceiverMonotonicClock, @unchecked Sendable {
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

private final class FakeReceiverAlarmScheduler: ReceiverAlarmScheduling, @unchecked Sendable {
    struct Entry {
        let scheduled: ScheduledReceiverAlarm
        let onWake: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var entries: [ScheduledReceiverAlarm: Entry] = [:]

    var activeAlarms: [ScheduledReceiverAlarm] {
        lock.withLock { Array(entries.keys) }
    }

    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {
        let key = ScheduledReceiverAlarm(epoch: epoch, alarm: alarm)
        lock.withLock { entries[key] = Entry(scheduled: key, onWake: onWake) }
    }

    func cancel(epoch: UInt64, alarm: Alarm) {
        let key = ScheduledReceiverAlarm(epoch: epoch, alarm: alarm)
        lock.withLock { _ = entries.removeValue(forKey: key) }
    }

    func drainDueAlarms(nowMs: UInt64) -> [ScheduledReceiverAlarm] {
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

    func fire(_ kind: TimerKind, link: UUID? = nil, clock: FakeReceiverClock) -> Bool {
        let match: Entry? = lock.withLock {
            guard let key = entries.keys.first(where: { $0.alarm.kind == kind && $0.alarm.link == link }) else {
                return nil
            }
            return entries[key]
        }
        guard let match else { return false }
        if clock.nowMs() < match.scheduled.alarm.dueMs {
            clock.set(match.scheduled.alarm.dueMs)
        }
        match.onWake()
        return true
    }

    func cancelAll() {
        lock.withLock { entries.removeAll() }
    }
}

private final class FakeReceiverSignaling: ReceiverSignalingDriving, @unchecked Sendable {
    private let lock = NSLock()
    var onReconcile: (@Sendable (UInt64, UInt16?, [UUID: LinkBoundary]) -> Void)?
    var asyncReconcileHook: (@Sendable (UInt64, UInt16?) async -> Void)?
    var commitRevisionProvider: @Sendable () -> UUID?
    var shouldBypassCommitWithError: SignalFailure?

    private(set) var reconcileTokens: [(UInt64, UInt16?)] = []
    private(set) var orderedCommands: [String] = []
    private(set) var committedAnswers: [(UUID, UUID, AnswerCommitDecision)] = []
    private(set) var rejectedReplies: [(UUID, UUID, NonAnswerReply)] = []
    private(set) var cancelPairingCount = 0

    init(activeRevision: UUID? = nil) {
        self.commitRevisionProvider = { activeRevision }
    }

    func reconcile(token: UInt64, port: UInt16?, activeLinkBoundaries: [UUID: LinkBoundary]) async {
        let (handler, asyncHook) = lock.withLock { () -> ((@Sendable (UInt64, UInt16?, [UUID: LinkBoundary]) -> Void)?, (@Sendable (UInt64, UInt16?) async -> Void)?) in
            reconcileTokens.append((token, port))
            orderedCommands.append("listen:\(token):\(port.map(String.init) ?? "stop")")
            return (onReconcile, asyncReconcileHook)
        }
        if let asyncHook {
            await asyncHook(token, port)
        }
        handler?(token, port, activeLinkBoundaries)
    }

    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        commit: @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> Result<Void, SignalFailure> {
        if let err = lock.withLock({ shouldBypassCommitWithError }) {
            return .failure(err)
        }
        guard let rev = lock.withLock({ commitRevisionProvider() }) else {
            return .failure(.notRecognised)
        }
        let ctx = AnswerCommitContext(
            exchangeID: UUID(),
            linkID: linkID,
            ticket: ticket,
            session: session,
            revision: rev,
            boundary: LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11)
        )
        let decision = commit(ctx)
        lock.withLock { committedAnswers.append((linkID, ticket, decision)) }
        switch decision {
        case .commit:
            return .success(())
        case .refuse(_, let failure):
            return .failure(failure)
        }
    }

    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply
    ) async -> Result<Void, SignalFailure> {
        lock.withLock { rejectedReplies.append((linkID, ticket, reply)) }
        return .success(())
    }

    func cancelAllPairing() async {
        lock.withLock {
            cancelPairingCount += 1
            orderedCommands.append("cancelPairing")
        }
    }
}

private final class FakeReceiverRTCLink: ReceiverRTCLinkHandle, @unchecked Sendable {
    let id: UUID
    let boundary: LinkBoundary
    private let lock = NSLock()
    var onEvent: (@Sendable (LinkEvent) -> Void)?
    var lastStatistics: RTCStatisticsSnapshot?
    var lastNegotiatedCodec: NegotiatedAudioCodec?
    var receivedAudioPackets: UInt64 = 0

    var answerResult: Result<Data, SignalFailure> = .success(Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8))
    var answerHandler: (@Sendable (Data) async -> Result<Data, SignalFailure>)?
    private(set) var sentControls: [Control] = []
    private(set) var closedReasons: [SignalFailure] = []
    private(set) var recheckBoundaryCalls = 0

    init(id: UUID, boundary: LinkBoundary) {
        self.id = id
        self.boundary = boundary
    }

    func acceptOfferAndPrepareAnswer(_ offerData: Data) async -> Result<Data, SignalFailure> {
        if let handler = lock.withLock({ answerHandler }) {
            return await handler(offerData)
        }
        return answerResult
    }

    func sendControl(_ control: Control) -> Bool {
        lock.withLock { sentControls.append(control) }
        return true
    }

    func recheckBoundary() {
        lock.withLock { recheckBoundaryCalls += 1 }
    }

    func close(reason: SignalFailure) {
        lock.withLock { closedReasons.append(reason) }
    }

    func emit(_ event: LinkEvent) {
        let cb = lock.withLock { onEvent }
        cb?(event)
    }
}

private final class FakeReceiverRTCLinkFactory: ReceiverRTCLinkCreating, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var createdLinks: [FakeReceiverRTCLink] = []
    var onCreate: (@Sendable (FakeReceiverRTCLink) -> Void)?

    func makeReceiverLink(id: UUID, boundary: LinkBoundary) throws -> any ReceiverRTCLinkHandle {
        let link = FakeReceiverRTCLink(id: id, boundary: boundary)
        let hook = lock.withLock { () -> (@Sendable (FakeReceiverRTCLink) -> Void)? in
            createdLinks.append(link)
            return onCreate
        }
        hook?(link)
        return link
    }

    func link(for id: UUID) -> FakeReceiverRTCLink? {
        lock.withLock { createdLinks.first(where: { $0.id == id }) }
    }
}

private final class FakePlayoutRouter: ReceiverPlayoutRouting, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var routedLinkID: UUID?
    private(set) var routeHistory: [UUID?] = []
    var failTargetIDs: Set<UUID> = []

    var activeRouteCount: Int {
        lock.withLock { routedLinkID == nil ? 0 : 1 }
    }

    func route(to link: (any ReceiverRTCLinkHandle)?) -> RouteResult {
        lock.withLock {
            routeHistory.append(link?.id)
            guard let link else {
                routedLinkID = nil
                return .cleared
            }
            if failTargetIDs.contains(link.id) {
                return .failed
            }
            routedLinkID = link.id
            return .switched
        }
    }
}

private final class FakeReceiverOutput: ReceiverOutputDriving, @unchecked Sendable {
    private let lock = NSLock()
    var onState: (@Sendable (UInt64, OutputState) -> Void)?
    var onDeviceReturned: (@Sendable () -> Void)?
    var levelDBFS: Float = -15.0
    var autoTransitionStateOnRun: OutputState? = .running

    private(set) var commands: [(token: UInt64, run: Bool)] = []
    private var _runningUnits: Int = 0
    private var _maxRunningUnits: Int = 0

    var runningOutputUnitCount: Int { lock.withLock { _runningUnits } }
    var maxRunningOutputUnitCount: Int { lock.withLock { _maxRunningUnits } }

    func setRunning(_ running: Bool, token: UInt64) {
        let (cb, nextState) = lock.withLock { () -> ((@Sendable (UInt64, OutputState) -> Void)?, OutputState?) in
            commands.append((token, running))
            if running {
                if autoTransitionStateOnRun == .running {
                    _runningUnits = 1
                    _maxRunningUnits = max(_maxRunningUnits, 1)
                }
                return (onState, autoTransitionStateOnRun)
            } else {
                _runningUnits = 0
                return (onState, .stopped)
            }
        }
        if let nextState {
            cb?(token, nextState)
        }
    }

    func emitDeviceReturned() {
        let cb = lock.withLock { onDeviceReturned }
        cb?()
    }
}

// MARK: - Tests

final class ReceiverEffectRunnerTests: XCTestCase {
    private static let isSlowMachine = ProcessInfo.processInfo.environment["SKYMIC_SLOW_MACHINE"] == "1"
    private let peerID = DeviceID(bytes: Array(UInt8(0x10)...UInt8(0x1F)))!
    private let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11)
    private let sampleSDP = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)

    private func waitUntil(
        timeoutSeconds: TimeInterval = 15.0,
        _ predicate: @Sendable () -> Bool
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

    func testAtomicAnswerCommitRoutesAudioAndTracksControlDelayed() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            } else {
                runner?.send(.listener(token: token, .stopped, invalidLinks: []))
            }
        }

        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        let listening = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }
        XCTAssertTrue(listening)

        let linkID = UUID()
        let ticket = UUID()
        let session = UUID()
        runner.sendSync(
            .offer(
                id: linkID,
                ticket: ticket,
                peer: peerID,
                revision: revision,
                session: session,
                boundary: boundary,
                sdp: sampleSDP
            )
        )

        // Wait for synchronous atomic commitAnswer to commit staged link B as verifying and start output.
        let committed = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.staged?.id == linkID && st.staged?.committed == true && st.output == .running
        }
        XCTAssertTrue(committed)
        XCTAssertEqual(signaling.committedAnswers.count, 1)
        XCTAssertEqual(signaling.committedAnswers.first?.2, .commit)

        let link = try XCTUnwrap(rtcFactory.link(for: linkID))
        link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        link.emit(.channelOpen)
        let sentInitialHealth = await waitUntil { !link.sentControls.isEmpty }
        XCTAssertTrue(sentInitialHealth)

        link.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        link.emit(.packets(5))

        let routed = await waitUntil {
            let snap = runner.currentSnapshot()
            return snap.machine.routedLinkID == linkID && router.routedLinkID == linkID
        }
        XCTAssertTrue(routed)
        XCTAssertEqual(runner.diagnosticsSnapshot().maxObservedConcurrentRoutes, 1)
        XCTAssertEqual(runner.diagnosticsSnapshot().maxObservedConcurrentOutputs, 1)

        // Keep audio packets arriving every 900 ms (so the 1500 ms .audio deadline stays fed past 4000 ms)
        // while letting the 3000 ms .sender deadline expire -> controlDelayed without silencing.
        var totalPackets: UInt64 = 5
        for _ in 0..<3 {
            clock.advance(by: 900)
            totalPackets += 45
            let expectedPackets = totalPackets
            link.emit(.packets(expectedPackets))
            let synced = await waitUntil { runner.currentSnapshot().machine.state.active?.rx == expectedPackets }
            XCTAssertTrue(synced)
        }
        clock.advance(by: 310) // 1000 + 2700 + 310 = 4010 ms (> 4000 ms .sender deadline, < 5200 ms .audio deadline)
        XCTAssertTrue(alarms.fire(.sender, link: linkID, clock: clock))
        let becameDelayed = await waitUntil { runner.currentSnapshot().machine.isControlDelayed }
        XCTAssertTrue(becameDelayed)
        XCTAssertEqual(router.routedLinkID, linkID, "Late control must never silence route")

        let impairedModel = MacReceiverModel.from(
            receiver: runner.currentSnapshot().machine,
            pairedDevice: PairedDeviceSummary(revision: revision, name: "iPad"),
            telemetry: AudioLinkTelemetry(levelDBFS: -22.0),
            microphonePermission: .granted,
            launchAtLogin: false,
            nowMs: clock.nowMs()
        )
        XCTAssertTrue(impairedModel.controlDelayed)
        XCTAssertTrue(impairedModel.muteStateUnknown)
        XCTAssertEqual(impairedModel.statusBadgeText, "Mute unknown")
        XCTAssertEqual(impairedModel.iconState, .muteUnknown)
        XCTAssertTrue(impairedModel.showsLiveAudioLevel)

        // Next verified snapshot clears controlDelayed.
        link.emit(.control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0)))
        let cleared = await waitUntil { !runner.currentSnapshot().machine.isControlDelayed }
        XCTAssertTrue(cleared)
    }

    func testMissingBlackHoleAndDeviceReturnedDriveReceiverMachineOutputTokens() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()
        output.autoTransitionStateOnRun = .deviceMissing

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }

        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        // Idle observation reports missing BlackHole via explicit `.blackHolePresent(false)`.
        runner.sendSync(.blackHolePresent(false))
        let idleMissing = await waitUntil { runner.currentSnapshot().machine.state.output == .deviceMissing }
        XCTAssertTrue(idleMissing)
        XCTAssertTrue(alarms.activeAlarms.allSatisfy { $0.alarm.kind != .outputRetry })

        // Offer commits while BlackHole is missing -> machine requests output open -> gets .deviceMissing.
        let linkID = UUID()
        let ticket = UUID()
        runner.sendSync(
            .offer(id: linkID, ticket: ticket, peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP)
        )
        let missingWithLink = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.staged?.committed == true && st.output == .deviceMissing
        }
        XCTAssertTrue(missingWithLink)
        let tokenBeforeReturn = runner.currentSnapshot().machine.state.outputToken

        // BlackHole returns -> BlackHoleOutput.onDeviceReturned feeds Event.deviceReturned -> new token opens output!
        output.autoTransitionStateOnRun = .running
        output.emitDeviceReturned()

        let recoveredOutput = await waitUntil {
            let st = runner.currentSnapshot().machine.state
            return st.output == .running && st.outputToken > tokenBeforeReturn
        }
        XCTAssertTrue(recoveredOutput)
    }

    func testRevocationClosesActiveLinkImmediatelyAndDetachesRoute() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        let linkID = UUID()
        runner.sendSync(
            .offer(id: linkID, ticket: UUID(), peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP)
        )
        _ = await waitUntil { runner.currentSnapshot().machine.state.staged?.committed == true }
        let link = try XCTUnwrap(rtcFactory.link(for: linkID))
        link.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        link.emit(.channelOpen)
        _ = await waitUntil { !link.sentControls.isEmpty }
        link.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        link.emit(.packets(3))
        _ = await waitUntil { router.routedLinkID == linkID }

        // Revoke credential on Mac.
        runner.sendSync(.credential(active: nil))
        XCTAssertNil(runner.currentSnapshot().machine.state.active)
        XCTAssertNil(runner.currentSnapshot().machine.routedLinkID)
        XCTAssertNil(router.routedLinkID)
        let closed = await waitUntil { !link.closedReasons.isEmpty }
        XCTAssertTrue(closed)

        // Any subsequent offer under old revision is rejected with .notRecognised.
        let rejectedTicket = UUID()
        runner.sendSync(
            .offer(id: UUID(), ticket: rejectedTicket, peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP)
        )
        let rejected = await waitUntil {
            signaling.rejectedReplies.contains { $0.1 == rejectedTicket && $0.2 == .notRecognised }
        }
        XCTAssertTrue(rejected)
    }

    func testOutputSampleAnalyzerMeasures440HzPitchLevelAndIgnoresDrainMode() {
        let clock = FakeReceiverClock(startMs: 1_000)
        #if DEBUG
        let probe = DebugOutputAudioProbe()
        let analyzer = OutputSampleAnalyzer(clock: clock, debugObserver: probe)
        #else
        let analyzer = OutputSampleAnalyzer(clock: clock)
        #endif
        let format = PCMFormat(sampleRate: 48_000, channels: 2)
        let frames = 480
        var buf = [Int16](repeating: 0, count: frames * 2)

        // While onDevice == false (drain mode), callbacks must be ignored.
        analyzer.setOnDevice(false, sampleRate: 48_000)
        for i in 0..<frames {
            let v = Int16(clamping: Int(llround(sin(2.0 * .pi * 440.0 * Double(i) / 48_000.0) * 8192.0)))
            buf[i * 2] = v
            buf[i * 2 + 1] = v
        }
        buf.withUnsafeBufferPointer { ptr in
            analyzer.recordOnAudioThread(samples: ptr.baseAddress!, frames: frames, format: format)
        }
        XCTAssertEqual(analyzer.snapshot().deviceCallbacks, 0)

        // Enable onDevice == true and push 12 blocks (5760 frames > 4096 FFT window) of 440 Hz tone at amplitude 8192 (~ -15.05 dBFS).
        analyzer.setOnDevice(true, sampleRate: 48_000)
        var phase = 0.0
        let step = 2.0 * .pi * 440.0 / 48_000.0
        for _ in 0..<12 {
            for i in 0..<frames {
                let sample = Int16(clamping: Int(llround(sin(phase) * 8192.0)))
                buf[i * 2] = sample
                buf[i * 2 + 1] = sample
                phase += step
            }
            buf.withUnsafeBufferPointer { ptr in
                analyzer.recordOnAudioThread(samples: ptr.baseAddress!, frames: frames, format: format)
            }
        }

        let snap = analyzer.snapshot()
        XCTAssertEqual(snap.deviceCallbacks, 12)
        XCTAssertEqual(snap.nonSilentCallbacks, 12)
        XCTAssertEqual(snap.gapsOver100Ms, 0)
        XCTAssertTrue(snap.isReceivingNonSilentAudio)
        XCTAssertEqual(snap.levelDBFS, -15.05, accuracy: 0.6)
        XCTAssertEqual(snap.leftLevelDBFS, -15.05, accuracy: 0.6)
        XCTAssertEqual(snap.rightLevelDBFS, -15.05, accuracy: 0.6)
        #if DEBUG
        if let pitch = probe.computeDominantPitchHz(sampleRate: 48_000) {
            XCTAssertEqual(pitch, 440.0, accuracy: 1.5)
        } else {
            XCTFail("Expected non-nil dominant pitch for 440 Hz sine wave")
        }
        #endif
    }

    @MainActor
    func testMacPairingCoordinatorValidatesCodeTokensSerializesCancelAndClearsOnPromotion() async throws {
        final class FakeCodeController: MacPairingCodeControlling, @unchecked Sendable {
            private let lock = NSLock()
            var nextToken: UInt64 = 1
            var events: [String] = []
            var suspendNextIssue = false
            var issueEntered = false
            var issueContinuation: CheckedContinuation<IssuedPairingCode, Error>?

            func issuePairingCode() async throws -> IssuedPairingCode {
                let (token, shouldSuspend) = lock.withLock { () -> (UInt64, Bool) in
                    let t = nextToken
                    nextToken += 1
                    events.append("issue:\(t)")
                    let s = suspendNextIssue
                    suspendNextIssue = false
                    return (t, s)
                }
                let code = try PairingCode.parse("2345-6789-ABCD")
                let info = IssuedPairingCode(token: token, code: code, expiresAtMs: 600_000)
                if shouldSuspend {
                    return try await withCheckedThrowingContinuation { cont in
                        lock.withLock {
                            issueEntered = true
                            issueContinuation = cont
                        }
                    }
                }
                return info
            }

            func resumeSuspendedIssue(token: UInt64) throws {
                let code = try PairingCode.parse("3456-789A-BCDE")
                let info = IssuedPairingCode(token: token, code: code, expiresAtMs: 600_000)
                let cont = lock.withLock { () -> CheckedContinuation<IssuedPairingCode, Error>? in
                    let c = issueContinuation
                    issueContinuation = nil
                    return c
                }
                cont?.resume(returning: info)
            }

            func cancelPairingCode() async {
                lock.withLock { events.append("cancel") }
            }

            var recordedEvents: [String] { lock.withLock { events } }
            var didEnterSuspendedIssue: Bool { lock.withLock { issueEntered } }
        }

        let clock = FakeReceiverClock(startMs: 1_000)
        let controller = FakeCodeController()
        var pairingActiveEvents: [Bool] = []
        var dismissWindowCount = 0
        let coord = MacPairingCoordinator(
            codeController: controller,
            clock: clock,
            onSheetChanged: { _ in },
            onPairingActiveChanged: { pairingActiveEvents.append($0) },
            onDismissWindowRequested: { dismissWindowCount += 1 },
            successAutoDismissDelayMs: 40
        )

        // Issue code #1, then regenerate code #2.
        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 1)

        coord.issueNewCode(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 2)

        // Stale expiry/void for code #1 must NOT clear code #2's UI!
        coord.handleCodeExpired(codeToken: 1, replacingDeviceName: nil)
        coord.handleCodeVoided(codeToken: 1, replacingDeviceName: nil)
        XCTAssertEqual(coord.activeCodeToken, 2)
        if case .active = coord.pairingSheet.status {} else {
            XCTFail("Stale expiry/void for token 1 must not clear active code token 2")
        }

        // Staging consumes code #2 immediately; then promotion of that staged revision clears presentation.
        let rev2 = UUID()
        coord.handleStagedPending(codeToken: 2, revision: rev2, replacingDeviceName: nil)
        XCTAssertNil(coord.activeCodeToken)
        XCTAssertNil(coord.activeCodeFormatted)
        XCTAssertNil(coord.pairingSheet.pasteText)
        XCTAssertEqual(coord.pairingSheet.status, .pendingConfirmation)

        coord.handlePromoted(revision: rev2)
        XCTAssertNil(coord.activeCodeToken)
        XCTAssertNil(coord.activeCodeFormatted)
        if case .succeeded = coord.pairingSheet.status {} else {
            XCTFail("Promotion must show dedicated .succeeded state before auto-dismissing, got \(coord.pairingSheet.status)")
        }
        let autoDismissed = await waitUntilMain(timeoutSeconds: 15.0) {
            !coord.isSheetVisible && dismissWindowCount == 1
        }
        XCTAssertTrue(autoDismissed, "Success state must automatically dismiss the pairing window")

        // Window close while an issuance task is suspended must NOT repopulate closed sheet
        // AND must serialize cancellation after the in-flight issue completes.
        controller.suspendNextIssue = true
        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        let entered = await waitUntilMain { controller.didEnterSuspendedIssue }
        XCTAssertTrue(entered)

        // Close window twice (e.g. title-bar close + onDisappear) -> idempotent!
        coord.closePairing()
        coord.closePairing()
        try controller.resumeSuspendedIssue(token: 3)
        await coord.drainPendingOperations()

        XCTAssertFalse(coord.isSheetVisible)
        XCTAssertNil(coord.activeCodeToken)
        if case .active = coord.pairingSheet.status {
            XCTFail("In-flight issuance completing after close must not repopulate closed pairing sheet")
        }
        XCTAssertEqual(
            controller.recordedEvents.last,
            "cancel",
            "Close must serialize cancellation AFTER the in-flight issue completes so no valid code remains"
        )
    }

    @MainActor
    func testMacPairingCoordinatorLostPairDoneSleepWakeDelayedPromotionAndRegenerationAfterExpiry() async throws {
        final class FakeCodeController: MacPairingCodeControlling, @unchecked Sendable {
            private let lock = NSLock()
            var nextToken: UInt64 = 1
            var cancelCount = 0

            func issuePairingCode() async throws -> IssuedPairingCode {
                let t = lock.withLock { () -> UInt64 in
                    let v = nextToken; nextToken += 1; return v
                }
                let code = try PairingCode.parse("2345-6789-ABCD")
                return IssuedPairingCode(token: t, code: code, expiresAtMs: 600_000)
            }

            func cancelPairingCode() async {
                lock.withLock { cancelCount += 1 }
            }
        }

        let clock = FakeReceiverClock(startMs: 1_000)
        let controller = FakeCodeController()
        var pairingActiveEvents: [Bool] = []
        var dismissWindowCount = 0
        let coord = MacPairingCoordinator(
            codeController: controller,
            clock: clock,
            onSheetChanged: { _ in },
            onPairingActiveChanged: { pairingActiveEvents.append($0) },
            onDismissWindowRequested: { dismissWindowCount += 1 },
            successAutoDismissDelayMs: 40
        )

        // 1. Lost PairDone: staging immediately clears consumed code and shows pending confirmation.
        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 1)
        XCTAssertEqual(pairingActiveEvents, [true])

        let stagedRev1 = UUID()
        coord.handleStagedPending(codeToken: 1, revision: stagedRev1, replacingDeviceName: nil)
        XCTAssertNil(coord.activeCodeToken, "Consumed code token must clear on staging")
        XCTAssertNil(coord.activeCodeFormatted, "Consumed code text must clear on staging")
        XCTAssertNil(coord.pairingSheet.pasteText, "Consumed code must not remain copyable")
        XCTAssertEqual(coord.pairingSheet.status, .pendingConfirmation)
        XCTAssertEqual(coord.stagedPendingRevision, stagedRev1)

        // 2. Delayed promotion after regeneration: user generates code #2 while stagedRev1 is still pending,
        //    then an authenticated Offer promotes stagedRev1. Code #2 MUST remain visible and intact!
        coord.issueNewCode(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 2)
        XCTAssertNil(coord.stagedPendingRevision)

        coord.handlePromoted(revision: stagedRev1)
        XCTAssertTrue(coord.isSheetVisible, "Delayed promotion of earlier attempt must not close newer presentation")
        XCTAssertEqual(coord.activeCodeToken, 2, "Newer active code token must remain intact")
        if case .active = coord.pairingSheet.status {} else {
            XCTFail("Delayed promotion of earlier attempt must not clear newer active code")
        }

        // 3. Sleep with sheet open: invalidates coordinator immediately; countdown on wake does NOT resume old code.
        coord.handleSleep(replacingDeviceName: nil)
        XCTAssertNil(coord.activeCodeToken)
        XCTAssertNil(coord.activeCodeFormatted)
        XCTAssertNil(coord.pairingSheet.pasteText)
        XCTAssertEqual(pairingActiveEvents.last, false, "Sleep must clear pairing-active state")
        if case .failed = coord.pairingSheet.status {} else {
            XCTFail("Expected failed/cancelled state after sleep, got \(coord.pairingSheet.status)")
        }

        // Wake ticks countdown: invalidated code MUST NOT reappear!
        clock.advance(by: 5_000)
        coord.updateCountdown(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        XCTAssertNil(coord.activeCodeToken)
        if case .active = coord.pairingSheet.status {
            XCTFail("Wake countdown must never resurrect a code invalidated by sleep")
        }

        // 4. Regenerating after sleep/expiry MUST restore pairingActive = true!
        coord.issueNewCode(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 3)
        XCTAssertEqual(pairingActiveEvents.last, true, "Regenerating code must restore machine pairing-active flag")

        // Expire code #3 (sends false), then regenerate code #4 -> MUST send true again!
        coord.handleCodeExpired(codeToken: 3, replacingDeviceName: nil)
        XCTAssertEqual(coord.pairingSheet.status, .expired)
        XCTAssertEqual(pairingActiveEvents.last, false)

        coord.issueNewCode(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 4)
        XCTAssertEqual(pairingActiveEvents.last, true, "Regeneration after expiry must restore pairing-active flag")

        // 5. Forget/revoke with matching cancelled code token invalidates visible code immediately.
        let forgotRev = UUID()
        coord.handleForgot(revision: forgotRev, cancelledCodeToken: 4, invalidatedRevisions: [forgotRev])
        XCTAssertNil(coord.activeCodeToken)
        XCTAssertNil(coord.pairingSheet.pasteText)
        XCTAssertEqual(pairingActiveEvents.last, false)
        if case .failed = coord.pairingSheet.status {} else {
            XCTFail("Successful forget must invalidate visible pairing code")
        }
    }

    #if DEBUG
    func testProductionAlarmSchedulerSuspendedWakeRefusesExpiredAnswerCommit() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        // Use the REAL production DispatchAlarmScheduler!
        let realScheduler = DispatchAlarmScheduler(clock: clock, label: "test.receiver.alarms")
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let answerStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseAnswer = OSAllocatedUnfairLock<CheckedContinuation<Result<Data, SignalFailure>, Never>?>(initialState: nil)
        let sdp = sampleSDP
        rtcFactory.onCreate = { link in
            link.answerHandler = { _ in
                await withCheckedContinuation { cont in
                    releaseAnswer.withLock { $0 = cont }
                    answerStarted.withLock { $0 = true }
                }
            }
        }

        let wakeSuspended = DispatchSemaphore(value: 0)
        let releaseWake = DispatchSemaphore(value: 0)
        let armedPause = OSAllocatedUnfairLock<Bool>(initialState: false)
        realScheduler.testingBeforeWakeDelivery = { scheduled in
            guard scheduled.alarm.kind == .answer else { return }
            let shouldPause = armedPause.withLock { f -> Bool in
                guard f else { return false }
                f = false
                return true
            }
            if shouldPause {
                wakeSuspended.signal()
                _ = releaseWake.wait(timeout: .now() + .seconds(15))
            }
        }

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: realScheduler
        )
        defer {
            releaseWake.signal()
            runner.shutdown()
        }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }

        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        let linkID = UUID()
        let ticket = UUID()
        runner.sendSync(
            .offer(id: linkID, ticket: ticket, peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sdp)
        )
        let answering = await waitUntil { answerStarted.withLock { $0 } }
        XCTAssertTrue(answering)

        // Find the real `.answer` alarm, advance clock past its deadline, and force its real timer
        // to fire and suspend right BEFORE delivering the wake to the runner!
        let answerAlarm = try XCTUnwrap(
            runner.currentSnapshot().machine.state.alarms.first(where: { $0.kind == .answer && $0.link == linkID })
        )
        armedPause.withLock { $0 = true }
        clock.set(answerAlarm.dueMs + 10)
        realScheduler.arm(epoch: runner.currentSnapshot().machine.state.epoch, alarm: answerAlarm) { [weak runner] in
            runner?.send(.deviceReturned)
        }
        XCTAssertEqual(wakeSuspended.wait(timeout: .now() + .seconds(15)), .success)

        // Now let `acceptOfferAndPrepareAnswer` complete and enter `commitAnswerSynchronously`
        // WHILE the timer wake is still suspended!
        let cont = releaseAnswer.withLock { c -> CheckedContinuation<Result<Data, SignalFailure>, Never>? in
            let v = c; c = nil; return v
        }
        cont?.resume(returning: .success(sdp))

        let committedChecked = await waitUntil { !signaling.committedAnswers.isEmpty }
        XCTAssertTrue(committedChecked)

        // The expired `.answer` deadline MUST win over the late commit!
        let decision = try XCTUnwrap(signaling.committedAnswers.first?.2)
        XCTAssertNotEqual(decision, .commit, "Expired answer deadline must refuse commit even when timer wake was suspended")
        XCTAssertNil(runner.currentSnapshot().machine.state.staged)

        releaseWake.signal()
    }
    #endif

    func testListenerAndCancelPairingCommandsExecuteInOrderAndInvalidateOnShutdown() async throws {
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling()
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let firstEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseFirst = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        signaling.asyncReconcileHook = { token, _ in
            if token == 1 {
                await withCheckedContinuation { cont in
                    releaseFirst.withLock { $0 = cont }
                    firstEntered.withLock { $0 = true }
                }
            }
        }

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )

        // Boot emits token 1 (listen), which blocks inside asyncReconcileHook.
        runner.sendSync(.boot(47_611))
        let entered1 = await waitUntil { firstEntered.withLock { $0 } }
        XCTAssertTrue(entered1)

        // While token 1 is in flight, sleep (cancelPairing + token 2 stop barrier) then wake (token 3 listen)!
        runner.sendSync(.sleep)
        runner.sendSync(.wake)

        // Release token 1: strict ordering requires token 2 (port: nil) to execute as a strict barrier
        // BEFORE token 3 (port: 47611), never skipped!
        releaseFirst.withLock { c -> CheckedContinuation<Void, Never>? in let v = c; c = nil; return v }?.resume()

        let ranWake = await waitUntil { signaling.reconcileTokens.contains { $0.0 == 3 && $0.1 == 47_611 } }
        XCTAssertTrue(ranWake)
        XCTAssertEqual(
            signaling.orderedCommands,
            ["listen:1:47611", "cancelPairing", "listen:2:stop", "listen:3:47611"],
            "Stop (port: nil) must act as an unskippable barrier between token 1 and wake token 3"
        )
        XCTAssertEqual(signaling.cancelPairingCount, 1)

        // Now verify shutdown invalidates pending queued commands.
        let countBeforeShutdown = signaling.orderedCommands.count
        runner.shutdown()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signaling.orderedCommands.count, countBeforeShutdown)
    }

    func testSleepStopBarrierClosesPreSleepSignalingConnectionSoItCannotSubmitOfferAfterWake() async throws {
        // Real SignalingListener + CoreCredentialExecutor + ReceiverEffectRunner end-to-end barrier test.
        final class FakePreSleepConnection: SignalingConnection, @unchecked Sendable {
            let connectionID = UUID()
            let remoteIPv4Hint: String?
            let boundary: LinkBoundary

            private let lock = NSLock()
            private var closed = false
            private var inboundQueue: [WireFrame] = []
            private var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
            private(set) var writtenFrames: [WireFrame] = []

            init(boundary: LinkBoundary) {
                self.boundary = boundary
                self.remoteIPv4Hint = boundary.remoteAddress
            }

            var isClosedSnapshot: Bool { lock.withLock { closed } }
            var recordedWrites: [WireFrame] { lock.withLock { writtenFrames } }

            func pushInbound(_ frame: WireFrame) {
                let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    guard !closed else { return nil }
                    if let w = readWaiter {
                        readWaiter = nil
                        return w
                    }
                    inboundQueue.append(frame)
                    return nil
                }
                waiter?.resume(returning: .success(frame))
            }

            func startAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> Result<LinkBoundary, SignalFailure> {
                lock.withLock { closed } ? .failure(.cancelled) : .success(boundary)
            }

            func connectAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> SignalingConnectResult {
                .connected(boundary)
            }

            func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
                let immediate: Result<WireFrame, SignalFailure>? = lock.withLock {
                    if closed { return .failure(.cancelled) }
                    if !inboundQueue.isEmpty { return .success(inboundQueue.removeFirst()) }
                    return nil
                }
                if let immediate { return immediate }
                return await withCheckedContinuation { cont in
                    let alreadyClosed: Bool = lock.withLock {
                        if closed { return true }
                        if !inboundQueue.isEmpty {
                            let f = inboundQueue.removeFirst()
                            cont.resume(returning: .success(f))
                            return false
                        }
                        readWaiter = cont
                        return false
                    }
                    if alreadyClosed {
                        cont.resume(returning: .failure(.cancelled))
                    }
                }
            }

            func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
                lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    writtenFrames.append(frame)
                    return .success(())
                }
            }

            func enqueueWriteFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64, completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void) {
                let res: Result<Void, SignalFailure> = lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    writtenFrames.append(frame)
                    return .success(())
                }
                completion(res)
            }

            func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
                lock.withLock { closed ? .cancelled : nil }
            }

            func checkLiveBeforeTicketTransfer() -> SignalFailure? {
                lock.withLock { closed ? .cancelled : nil }
            }

            func stopDisconnectWatch() {}

            func close() {
                let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    closed = true
                    let w = readWaiter
                    readWaiter = nil
                    return w
                }
                waiter?.resume(returning: .failure(.cancelled))
            }

            func closeAndWaitForDescriptorClosed() async {
                close()
            }
        }

        final class FakeTransportListener: SignalingTransportListener, @unchecked Sendable {
            private let lock = NSLock()
            var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
            private(set) var stopped = false

            func start(
                onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
                onRuntimeFailure: @escaping @Sendable (String) -> Void
            ) async -> Result<Void, SignalingBindError> {
                lock.withLock { self.onNewConnection = onNewConnection }
                return .success(())
            }

            func stop() async {
                lock.withLock {
                    stopped = true
                    onNewConnection = nil
                }
            }

            func inject(_ conn: any SignalingConnection) {
                let cb = lock.withLock { onNewConnection }
                cb?(conn)
            }
        }

        final class FakeListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var created: [FakeTransportListener] = []

            func makeListener(localAddress: String, interfaceName: String, interfaceIndex: UInt32, port: UInt16) throws -> any SignalingTransportListener {
                let l = FakeTransportListener()
                lock.withLock { created.append(l) }
                return l
            }

            var allCreated: [FakeTransportListener] { lock.withLock { created } }
        }

        final class ControlledIdentityProvider: TailscaleIdentityProvider, @unchecked Sendable {
            let identity: TailscaleIdentity
            private let lock = NSLock()
            private var callCount = 0
            private var suspendOnCall: Int?
            private var entered = false
            private var waiter: CheckedContinuation<TailscaleIdentity, Error>?

            init(identity: TailscaleIdentity) { self.identity = identity }

            func suspendNextCall(_ n: Int) { lock.withLock { suspendOnCall = n } }
            var didEnterSuspended: Bool { lock.withLock { entered } }

            func releaseSuspended() {
                let w = lock.withLock { () -> CheckedContinuation<TailscaleIdentity, Error>? in
                    let c = waiter; waiter = nil; return c
                }
                w?.resume(returning: identity)
            }

            func currentIdentity() async throws -> TailscaleIdentity {
                let shouldSuspend = lock.withLock { () -> Bool in
                    callCount += 1
                    return suspendOnCall == callCount
                }
                if shouldSuspend {
                    return try await withCheckedThrowingContinuation { cont in
                        lock.withLock {
                            entered = true
                            waiter = cont
                        }
                    }
                }
                return identity
            }
        }

        struct FixedInterfaceProvider: LocalInterfaceProvider {
            let iface: LocalInterfaceAddress
            func ipv4Interfaces() -> [LocalInterfaceAddress] { [iface] }
        }

        let localID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
        let peerRevision = UUID()
        let sharedKey = Data(repeating: 0x5A, count: 32)
        let peerRecord = PeerRecord(id: peerID, revision: peerRevision, name: "iPad", key: sharedKey, endpoint: nil)!
        let store = InMemoryPairingStore()
        try store.replaceLocal(peerRecord)

        let clock = FakeReceiverClock(startMs: 1_000)
        let sigClock = ContinuousSignalingClock()
        let alarms = FakeReceiverAlarmScheduler()
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let identity = TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.10.2"])!
        let idProvider = ControlledIdentityProvider(identity: identity)
        let ifProvider = FixedInterfaceProvider(iface: LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.10.1"))
        let listenerFactory = FakeListenerFactory()

        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: store,
            clock: sigClock,
            callbacks: CoreServerCallbacks()
        )

        final class RunnerBox: @unchecked Sendable {
            weak var runner: ReceiverEffectRunner?
            let offersReceived = OSAllocatedUnfairLock<Int>(initialState: 0)
        }
        let box = RunnerBox()

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            executor: executor,
            identityProvider: idProvider,
            interfaceProvider: ifProvider,
            listenerFactory: listenerFactory,
            clock: sigClock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, invalidLinks in
                    box.runner?.send(.listener(token: token, state, invalidLinks: invalidLinks))
                },
                onListenerFailed: { token in
                    box.runner?.send(.listenerFailed(token))
                },
                onBoundaryInvalidated: nil,
                onOffer: { linkID, ticket, peer, rev, session, boundary, sdp in
                    box.offersReceived.withLock { $0 += 1 }
                    box.runner?.send(.offer(id: linkID, ticket: ticket, peer: peer, revision: rev, session: session, boundary: boundary, sdp: sdp))
                },
                onTicketCancelled: { linkID, ticket in
                    box.runner?.send(.cancelled(id: linkID, ticket: ticket))
                },
                onReplied: { linkID, ticket, result in
                    box.runner?.send(.replied(id: linkID, ticket: ticket, result))
                }
            )
        )

        let driver = ProductionReceiverSignalingDriver(listener: listener, executor: executor)
        let runner = ReceiverEffectRunner(
            signaling: driver,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        box.runner = runner
        defer {
            runner.shutdown()
            Task {
                await listener.stop()
                await executor.stop()
            }
        }

        runner.sendSync(.credential(active: peerRevision))
        runner.sendSync(.boot(47_611))
        let listening1 = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }
        XCTAssertTrue(listening1)
        XCTAssertEqual(listenerFactory.allCreated.count, 1)

        // Admit a pre-sleep connection and complete Hello -> Challenge on generation 1!
        let connBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.2", index: 11)
        let preSleepConn = FakePreSleepConnection(boundary: connBoundary)
        let clientStore = InMemoryPairingStore()
        let macRecord = PeerRecord(id: localID, revision: peerRevision, name: "Mac", key: sharedKey, endpoint: "100.64.10.1:47611")!
        try clientStore.replaceLocal(macRecord)
        let clientCodec = CoreClientSessionCodec(localID: peerID, pinnedPeer: macRecord, store: clientStore, clock: sigClock)
        let helloFrame = try await clientCodec.encodeHello().get().frame
        listenerFactory.allCreated[0].inject(preSleepConn)
        preSleepConn.pushInbound(helloFrame)

        let gotChallenge = await waitUntil { preSleepConn.recordedWrites.contains { $0.rawType == FrameType.challenge.rawValue } }
        XCTAssertTrue(gotChallenge, "Pre-sleep connection must complete Hello/Challenge before sleep")
        let challengeFrame = try XCTUnwrap(preSleepConn.recordedWrites.first { $0.rawType == FrameType.challenge.rawValue })
        _ = try await clientCodec.verifyChallenge(challengeFrame, waitToken: 1).get()

        // Suspend the next reconcile (token 2 via pathChanged), then fire sleep (token 3 stop barrier) + wake (token 4)!
        idProvider.suspendNextCall(2)
        runner.sendSync(.pathChanged)
        let suspended2 = await waitUntil { idProvider.didEnterSuspended }
        XCTAssertTrue(suspended2)

        runner.sendSync(.sleep)
        runner.sendSync(.wake)

        // Release suspended token 2 -> stop barrier (token 3) MUST tear down listener generation 1 & close preSleepConn
        // BEFORE wake (token 4) creates a fresh listener generation 2!
        idProvider.releaseSuspended()

        let recreatedAfterWake = await waitUntil { listenerFactory.allCreated.count == 2 && preSleepConn.isClosedSnapshot }
        XCTAssertTrue(recreatedAfterWake, "Stop barrier must tear down pre-sleep listener and close pre-sleep connection before wake starts new listener")
        XCTAssertTrue(listenerFactory.allCreated[0].stopped)

        // Attempt to submit a valid signed Offer over the pre-sleep connection after wake: MUST NOT be accepted!
        let offerFrame = try await clientCodec.encodeOffer(session: UUID(), sdp: sampleSDP).get().frame
        preSleepConn.pushInbound(offerFrame)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(box.offersReceived.withLock { $0 }, 0, "Pre-sleep connection must never be able to submit an Offer after wake")
    }

    /// sighang2 regression: tests the exact order sleep -> wake -> late pre-sleep identity result.
    /// Sleep MUST supersede a running reconcile immediately (without waiting for its stalled identity query)
    /// and invalidate its listener generation; wake starts a fresh identity query after sleep's stop barrier;
    /// and a late pre-sleep identity result completing after wake MUST NOT restore or retain the old listener.
    func testSleepImmediatelySupersedesRunningReconcileInvalidatesListenerAndRejectsLatePreSleepIdentityAfterWake() async throws {
        final class FakePreSleepConn: SignalingConnection, @unchecked Sendable {
            let connectionID = UUID()
            let remoteIPv4Hint: String?
            let boundary: LinkBoundary
            private let lock = NSLock()
            private var closed = false
            private var inboundQueue: [WireFrame] = []
            private var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
            private(set) var writtenFrames: [WireFrame] = []

            init(boundary: LinkBoundary) {
                self.boundary = boundary
                self.remoteIPv4Hint = boundary.remoteAddress
            }
            var isClosedSnapshot: Bool { lock.withLock { closed } }
            var recordedWrites: [WireFrame] { lock.withLock { writtenFrames } }

            func pushInbound(_ frame: WireFrame) {
                let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    guard !closed else { return nil }
                    if let w = readWaiter { readWaiter = nil; return w }
                    inboundQueue.append(frame)
                    return nil
                }
                waiter?.resume(returning: .success(frame))
            }

            func startAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> Result<LinkBoundary, SignalFailure> {
                lock.withLock { closed } ? .failure(.cancelled) : .success(boundary)
            }
            func connectAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> SignalingConnectResult {
                .connected(boundary)
            }
            func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
                let immediate: Result<WireFrame, SignalFailure>? = lock.withLock {
                    if closed { return .failure(.cancelled) }
                    if !inboundQueue.isEmpty { return .success(inboundQueue.removeFirst()) }
                    return nil
                }
                if let immediate { return immediate }
                return await withCheckedContinuation { cont in
                    let alreadyClosed: Bool = lock.withLock {
                        if closed { return true }
                        if !inboundQueue.isEmpty {
                            let f = inboundQueue.removeFirst()
                            cont.resume(returning: .success(f))
                            return false
                        }
                        readWaiter = cont
                        return false
                    }
                    if alreadyClosed { cont.resume(returning: .failure(.cancelled)) }
                }
            }
            func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
                lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    writtenFrames.append(frame)
                    return .success(())
                }
            }
            func enqueueWriteFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64, completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void) {
                let res: Result<Void, SignalFailure> = lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    writtenFrames.append(frame)
                    return .success(())
                }
                completion(res)
            }
            func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
                lock.withLock { closed ? .cancelled : nil }
            }
            func checkLiveBeforeTicketTransfer() -> SignalFailure? {
                lock.withLock { closed ? .cancelled : nil }
            }
            func stopDisconnectWatch() {}
            func close() {
                let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    closed = true
                    let w = readWaiter
                    readWaiter = nil
                    return w
                }
                waiter?.resume(returning: .failure(.cancelled))
            }
            func closeAndWaitForDescriptorClosed() async { close() }
        }

        final class FakeTransport: SignalingTransportListener, @unchecked Sendable {
            private let lock = NSLock()
            var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
            private(set) var stopped = false
            func start(
                onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
                onRuntimeFailure: @escaping @Sendable (String) -> Void
            ) async -> Result<Void, SignalingBindError> {
                lock.withLock { self.onNewConnection = onNewConnection }
                return .success(())
            }
            func stop() async {
                lock.withLock { stopped = true; onNewConnection = nil }
            }
            func inject(_ conn: any SignalingConnection) {
                let cb = lock.withLock { onNewConnection }
                cb?(conn)
            }
        }

        final class FakeFactory: SignalingTransportListenerFactory, @unchecked Sendable {
            private let lock = NSLock()
            private var created: [FakeTransport] = []
            func makeListener(localAddress: String, interfaceName: String, interfaceIndex: UInt32, port: UInt16) throws -> any SignalingTransportListener {
                let t = FakeTransport()
                lock.withLock { created.append(t) }
                return t
            }
            var allCreated: [FakeTransport] { lock.withLock { created } }
        }

        // Stubborn identity provider: calls #2 (pre-sleep recheck) and #3 (post-wake) intentionally
        // ignore cancellation and only resolve when explicitly released by the test, allowing exact
        // ordering: sleep -> wake -> late pre-sleep identity result -> fresh post-wake identity result.
        final class ScriptedIdentityProvider: TailscaleIdentityProvider, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            private var enteredCalls: Set<Int> = []
            private var waiters: [Int: CheckedContinuation<TailscaleIdentity, Error>] = [:]
            let initialIdentity: TailscaleIdentity

            init(initialIdentity: TailscaleIdentity) { self.initialIdentity = initialIdentity }

            func hasEntered(call n: Int) -> Bool { lock.withLock { enteredCalls.contains(n) } }
            func totalCalls() -> Int { lock.withLock { callCount } }

            func release(call n: Int, with identity: TailscaleIdentity) {
                let waiter = lock.withLock { waiters.removeValue(forKey: n) }
                waiter?.resume(returning: identity)
            }

            func releaseAllPending(with identity: TailscaleIdentity) {
                let all = lock.withLock { () -> [CheckedContinuation<TailscaleIdentity, Error>] in
                    let values = Array(waiters.values)
                    waiters.removeAll()
                    return values
                }
                for w in all { w.resume(returning: identity) }
            }

            func currentIdentity() async throws -> TailscaleIdentity {
                let n = lock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                if n == 1 {
                    lock.withLock { _ = enteredCalls.insert(1) }
                    return initialIdentity
                }
                return try await withCheckedThrowingContinuation { cont in
                    lock.withLock {
                        enteredCalls.insert(n)
                        waiters[n] = cont
                    }
                }
            }
        }

        struct FixedIfaceProvider: LocalInterfaceProvider {
            let iface: LocalInterfaceAddress
            func ipv4Interfaces() -> [LocalInterfaceAddress] { [iface] }
        }

        let localID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
        let peerRevision = UUID()
        let sharedKey = Data(repeating: 0x5B, count: 32)
        let peerRecord = PeerRecord(id: peerID, revision: peerRevision, name: "iPad", key: sharedKey, endpoint: nil)!
        let store = InMemoryPairingStore()
        try store.replaceLocal(peerRecord)

        let clock = FakeReceiverClock(startMs: 1_000)
        let sigClock = ContinuousSignalingClock()
        let alarms = FakeReceiverAlarmScheduler()
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let preSleepIdentity = TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.10.2"])!
        let postWakeIdentity = TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.10.2", "100.64.10.3"])!
        let idProvider = ScriptedIdentityProvider(initialIdentity: preSleepIdentity)
        defer { idProvider.releaseAllPending(with: postWakeIdentity) }

        let ifProvider = FixedIfaceProvider(iface: LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.10.1"))
        let listenerFactory = FakeFactory()
        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: store,
            clock: sigClock,
            callbacks: CoreServerCallbacks()
        )

        final class RunnerBox: @unchecked Sendable {
            weak var runner: ReceiverEffectRunner?
            let offersReceived = OSAllocatedUnfairLock<Int>(initialState: 0)
        }
        let box = RunnerBox()

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(listenerStartupTimeoutMs: 30_000),
            executor: executor,
            identityProvider: idProvider,
            interfaceProvider: ifProvider,
            listenerFactory: listenerFactory,
            clock: sigClock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, invalidLinks in
                    box.runner?.send(.listener(token: token, state, invalidLinks: invalidLinks))
                },
                onListenerFailed: { token in
                    box.runner?.send(.listenerFailed(token))
                },
                onBoundaryInvalidated: nil,
                onOffer: { linkID, ticket, peer, rev, session, boundary, sdp in
                    box.offersReceived.withLock { $0 += 1 }
                    box.runner?.send(.offer(id: linkID, ticket: ticket, peer: peer, revision: rev, session: session, boundary: boundary, sdp: sdp))
                },
                onTicketCancelled: { linkID, ticket in
                    box.runner?.send(.cancelled(id: linkID, ticket: ticket))
                },
                onReplied: { linkID, ticket, result in
                    box.runner?.send(.replied(id: linkID, ticket: ticket, result))
                }
            )
        )

        let driver = ProductionReceiverSignalingDriver(listener: listener, executor: executor)
        let runner = ReceiverEffectRunner(
            signaling: driver,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        box.runner = runner
        defer {
            runner.shutdown()
            Task {
                await listener.stop()
                await executor.stop()
            }
        }

        // 1. Boot succeeds on listener generation 1 and admits a pre-sleep connection through Hello -> Challenge.
        runner.sendSync(.credential(active: peerRevision))
        runner.sendSync(.boot(47_611))
        let listening1 = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }
        XCTAssertTrue(listening1)
        XCTAssertEqual(listenerFactory.allCreated.count, 1)

        let connBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.2", index: 11)
        let preSleepConn = FakePreSleepConn(boundary: connBoundary)
        let clientStore = InMemoryPairingStore()
        let macRecord = PeerRecord(id: localID, revision: peerRevision, name: "Mac", key: sharedKey, endpoint: "100.64.10.1:47611")!
        try clientStore.replaceLocal(macRecord)
        let clientCodec = CoreClientSessionCodec(localID: peerID, pinnedPeer: macRecord, store: clientStore, clock: sigClock)
        let helloFrame = try await clientCodec.encodeHello().get().frame
        listenerFactory.allCreated[0].inject(preSleepConn)
        preSleepConn.pushInbound(helloFrame)

        let gotChallenge = await waitUntil { preSleepConn.recordedWrites.contains { $0.rawType == FrameType.challenge.rawValue } }
        XCTAssertTrue(gotChallenge)
        let challengeFrame = try XCTUnwrap(preSleepConn.recordedWrites.first { $0.rawType == FrameType.challenge.rawValue })
        _ = try await clientCodec.verifyChallenge(challengeFrame, waitToken: 1).get()

        // 2. Start a pre-sleep reconcile (pathChanged -> call #2) that remains stalled in Tailscale identity lookup.
        runner.sendSync(.pathChanged)
        let enteredPreSleepQuery = await waitUntil { idProvider.hasEntered(call: 2) }
        XCTAssertTrue(enteredPreSleepQuery)

        // 3. SLEEP: MUST supersede running reconcile AT ONCE and tear down/invalidate listener generation 1
        //    WITHOUT waiting for call #2 to return!
        runner.sendSync(.sleep)

        let tornDownOnSleep = await waitUntil(timeoutSeconds: 15.0) {
            listenerFactory.allCreated[0].stopped && preSleepConn.isClosedSnapshot
        }
        XCTAssertTrue(
            tornDownOnSleep,
            "Sleep must immediately supersede running reconcile and stop pre-sleep listener + connections while pre-sleep identity is still pending"
        )
        let stateDuringSleep = await listener.currentState
        XCTAssertEqual(stateDuringSleep, .stopped)
        let boundaryValidDuringSleep = await listener.isBoundaryValid(connBoundary)
        XCTAssertFalse(boundaryValidDuringSleep, "Sleep must invalidate installed Tailscale identity before wake")

        // 4. WAKE: Starts fresh post-wake reconcile (call #3), STILL while pre-sleep call #2 has not returned.
        runner.sendSync(.wake)
        let enteredPostWakeQuery = await waitUntil(timeoutSeconds: 15.0) { idProvider.hasEntered(call: 3) }
        XCTAssertTrue(enteredPostWakeQuery, "Wake must start a fresh post-wake identity query after sleep's stop barrier")
        XCTAssertEqual(listenerFactory.allCreated.count, 1, "No listener may be active before fresh post-wake identity succeeds")

        // 5. LATE PRE-SLEEP IDENTITY RESULT (call #2 returns AFTER wake while call #3 is still pending):
        //    MUST be ignored — must NOT install pre-sleep identity, must NOT restore or retain old listener!
        idProvider.release(call: 2, with: preSleepIdentity)
        try? await Task.sleep(for: .milliseconds(80))

        let stateAfterLatePreSleep = await listener.currentState
        XCTAssertEqual(stateAfterLatePreSleep, .stopped, "Late pre-sleep identity result after wake must never restore or start a listener")
        let boundaryValidAfterLatePreSleep = await listener.isBoundaryValid(connBoundary)
        XCTAssertFalse(boundaryValidAfterLatePreSleep, "Late pre-sleep identity result after wake must never install identity")
        XCTAssertEqual(listenerFactory.allCreated.count, 1)

        // Pre-sleep connection must still be dead and unable to submit an Offer.
        let offerFrame = try await clientCodec.encodeOffer(session: UUID(), sdp: sampleSDP).get().frame
        preSleepConn.pushInbound(offerFrame)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(box.offersReceived.withLock { $0 }, 0)

        // 6. Fresh post-wake identity result (call #3) succeeds -> creates brand-new listener generation 2.
        idProvider.release(call: 3, with: postWakeIdentity)
        let listeningAfterWake = await waitUntil(timeoutSeconds: 15.0) {
            if case .listening = runner.currentSnapshot().machine.state.listener,
               listenerFactory.allCreated.count == 2
            {
                return true
            }
            return false
        }
        XCTAssertTrue(listeningAfterWake, "Fresh post-wake identity result must start a new listener generation")
        let newPeerBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.3", index: 11)
        let newPeerValidAfterWake = await listener.isBoundaryValid(newPeerBoundary)
        XCTAssertTrue(newPeerValidAfterWake, "Post-wake listener must reflect fresh post-wake peer allowlist")
    }

    /// sighang3-review regression: a non-stop replacement reconcile arriving while an earlier reconcile
    /// is inside its Tailscale identity request must NOT cancel its predecessor before the listener has
    /// accepted the newer token, must NEVER treat cancellation as an identity failure or invalidate a
    /// healthy identity, and must let pending pairing and Offer connections finish cleanly.
    func testNonStopReplacementReconcileKeepsHealthyIdentityAndFinishesPendingPairingAndOffer() async throws {
        final class FakePendingConn: SignalingConnection, @unchecked Sendable {
            let connectionID = UUID()
            let remoteIPv4Hint: String?
            let boundary: LinkBoundary
            private let lock = NSLock()
            private var closed = false
            private var inboundQueue: [WireFrame] = []
            private var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
            private(set) var writtenFrames: [WireFrame] = []

            init(boundary: LinkBoundary) {
                self.boundary = boundary
                self.remoteIPv4Hint = boundary.remoteAddress
            }
            var isClosedSnapshot: Bool { lock.withLock { closed } }
            var recordedWrites: [WireFrame] { lock.withLock { writtenFrames } }

            func pushInbound(_ frame: WireFrame) {
                let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    guard !closed else { return nil }
                    if let w = readWaiter { readWaiter = nil; return w }
                    inboundQueue.append(frame)
                    return nil
                }
                waiter?.resume(returning: .success(frame))
            }

            func startAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> Result<LinkBoundary, SignalFailure> {
                lock.withLock { closed } ? .failure(.cancelled) : .success(boundary)
            }
            func connectAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> SignalingConnectResult {
                .connected(boundary)
            }
            func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
                let immediate: Result<WireFrame, SignalFailure>? = lock.withLock {
                    if closed { return .failure(.cancelled) }
                    if !inboundQueue.isEmpty { return .success(inboundQueue.removeFirst()) }
                    return nil
                }
                if let immediate { return immediate }
                return await withCheckedContinuation { cont in
                    let alreadyClosed: Bool = lock.withLock {
                        if closed { return true }
                        if !inboundQueue.isEmpty {
                            let f = inboundQueue.removeFirst()
                            cont.resume(returning: .success(f))
                            return false
                        }
                        readWaiter = cont
                        return false
                    }
                    if alreadyClosed { cont.resume(returning: .failure(.cancelled)) }
                }
            }
            func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
                lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    writtenFrames.append(frame)
                    return .success(())
                }
            }
            func enqueueWriteFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64, completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void) {
                let res: Result<Void, SignalFailure> = lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    writtenFrames.append(frame)
                    return .success(())
                }
                completion(res)
            }
            func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
                lock.withLock { closed ? .cancelled : nil }
            }
            func checkLiveBeforeTicketTransfer() -> SignalFailure? {
                lock.withLock { closed ? .cancelled : nil }
            }
            func stopDisconnectWatch() {}
            func close() {
                let waiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    closed = true
                    let w = readWaiter
                    readWaiter = nil
                    return w
                }
                waiter?.resume(returning: .failure(.cancelled))
            }
            func closeAndWaitForDescriptorClosed() async { close() }
        }

        final class FakeTransport: SignalingTransportListener, @unchecked Sendable {
            private let lock = NSLock()
            var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
            private(set) var stopped = false
            func start(
                onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
                onRuntimeFailure: @escaping @Sendable (String) -> Void
            ) async -> Result<Void, SignalingBindError> {
                lock.withLock { self.onNewConnection = onNewConnection }
                return .success(())
            }
            func stop() async {
                lock.withLock { stopped = true; onNewConnection = nil }
            }
            func inject(_ conn: any SignalingConnection) {
                let cb = lock.withLock { onNewConnection }
                cb?(conn)
            }
        }

        final class FakeFactory: SignalingTransportListenerFactory, @unchecked Sendable {
            private let lock = NSLock()
            private var created: [FakeTransport] = []
            func makeListener(localAddress: String, interfaceName: String, interfaceIndex: UInt32, port: UInt16) throws -> any SignalingTransportListener {
                let t = FakeTransport()
                lock.withLock { created.append(t) }
                return t
            }
            var allCreated: [FakeTransport] { lock.withLock { created } }
        }

        final class CancellableIdentityProvider: TailscaleIdentityProvider, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            private var enteredCalls: Set<Int> = []
            private var cancelledCalls: Set<Int> = []
            private var waiters: [Int: CheckedContinuation<TailscaleIdentity, Error>] = [:]
            let identity: TailscaleIdentity

            init(identity: TailscaleIdentity) { self.identity = identity }

            func hasEntered(call n: Int) -> Bool { lock.withLock { enteredCalls.contains(n) } }
            func wasCancelled(call n: Int) -> Bool { lock.withLock { cancelledCalls.contains(n) } }

            func release(call n: Int, with value: TailscaleIdentity) {
                let waiter = lock.withLock { waiters.removeValue(forKey: n) }
                waiter?.resume(returning: value)
            }

            func releaseAllPending() {
                let all = lock.withLock { () -> [CheckedContinuation<TailscaleIdentity, Error>] in
                    let values = Array(waiters.values)
                    waiters.removeAll()
                    return values
                }
                for w in all { w.resume(returning: identity) }
            }

            func currentIdentity() async throws -> TailscaleIdentity {
                let n = lock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                if n == 1 {
                    lock.withLock { _ = enteredCalls.insert(1) }
                    return identity
                }
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        let cancelNow: Bool = lock.withLock {
                            enteredCalls.insert(n)
                            if Task.isCancelled {
                                cancelledCalls.insert(n)
                                return true
                            }
                            waiters[n] = cont
                            return false
                        }
                        if cancelNow {
                            cont.resume(throwing: CancellationError())
                        }
                    }
                } onCancel: {
                    let waiter: CheckedContinuation<TailscaleIdentity, Error>? = lock.withLock {
                        cancelledCalls.insert(n)
                        return waiters.removeValue(forKey: n)
                    }
                    waiter?.resume(throwing: CancellationError())
                }
            }
        }

        final class GatedSignalingDriver: ReceiverSignalingDriving, @unchecked Sendable {
            private let inner: ProductionReceiverSignalingDriver
            private let gatedToken: UInt64
            private let lock = NSLock()
            private var reachedGatedToken = false
            private var released = false
            private var gateWaiter: CheckedContinuation<Void, Never>?

            init(inner: ProductionReceiverSignalingDriver, gatedToken: UInt64) {
                self.inner = inner
                self.gatedToken = gatedToken
            }

            var didReachGatedToken: Bool { lock.withLock { reachedGatedToken } }

            func releaseGate() {
                let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    released = true
                    let c = gateWaiter
                    gateWaiter = nil
                    return c
                }
                w?.resume()
            }

            func reconcile(token: UInt64, port: UInt16?, activeLinkBoundaries: [UUID: LinkBoundary]) async {
                if token == gatedToken, port != nil {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let resumeNow: Bool = lock.withLock {
                            reachedGatedToken = true
                            if released { return true }
                            gateWaiter = cont
                            return false
                        }
                        if resumeNow { cont.resume() }
                    }
                }
                await inner.reconcile(token: token, port: port, activeLinkBoundaries: activeLinkBoundaries)
            }

            func commitAnswer(
                linkID: UUID,
                ticket: UUID,
                session: UUID,
                sdp: Data,
                commit: @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
            ) async -> Result<Void, SignalFailure> {
                await inner.commitAnswer(linkID: linkID, ticket: ticket, session: session, sdp: sdp, commit: commit)
            }

            func reject(
                linkID: UUID,
                ticket: UUID,
                session: UUID,
                reply: NonAnswerReply
            ) async -> Result<Void, SignalFailure> {
                await inner.reject(linkID: linkID, ticket: ticket, session: session, reply: reply)
            }

            func cancelAllPairing() async {
                await inner.cancelAllPairing()
            }
        }

        struct FixedIfaceProvider: LocalInterfaceProvider {
            let iface: LocalInterfaceAddress
            func ipv4Interfaces() -> [LocalInterfaceAddress] { [iface] }
        }

        let localID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
        let newPairPeerID = DeviceID(bytes: Array(UInt8(0x71)...UInt8(0x80)))!
        let peerRevision = UUID()
        let sharedKey = Data(repeating: 0x5C, count: 32)
        let peerRecord = PeerRecord(id: peerID, revision: peerRevision, name: "iPad", key: sharedKey, endpoint: nil)!
        let store = InMemoryPairingStore()
        try store.replaceLocal(peerRecord)

        let clock = FakeReceiverClock(startMs: 1_000)
        let sigClock = ContinuousSignalingClock()
        let alarms = FakeReceiverAlarmScheduler()
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let answerEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let answerCont = OSAllocatedUnfairLock<CheckedContinuation<Result<Data, SignalFailure>, Never>?>(initialState: nil)
        let answerSDP = sampleSDP
        rtcFactory.onCreate = { link in
            link.answerHandler = { _ in
                await withCheckedContinuation { (cont: CheckedContinuation<Result<Data, SignalFailure>, Never>) in
                    answerCont.withLock { $0 = cont }
                    answerEntered.withLock { $0 = true }
                }
            }
        }
        defer {
            answerCont.withLock { c -> CheckedContinuation<Result<Data, SignalFailure>, Never>? in let v = c; c = nil; return v }?.resume(returning: .failure(.cancelled))
        }

        let healthyIdentity = TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.10.2"])!
        let idProvider = CancellableIdentityProvider(identity: healthyIdentity)
        defer { idProvider.releaseAllPending() }

        let ifProvider = FixedIfaceProvider(iface: LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.10.1"))
        let listenerFactory = FakeFactory()
        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: store,
            clock: sigClock,
            callbacks: CoreServerCallbacks()
        )

        final class RunnerBox: @unchecked Sendable {
            weak var runner: ReceiverEffectRunner?
            let stateHistory = OSAllocatedUnfairLock<[(UInt64, ListenerState)]>(initialState: [])
        }
        let box = RunnerBox()

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(listenerStartupTimeoutMs: 30_000),
            executor: executor,
            identityProvider: idProvider,
            interfaceProvider: ifProvider,
            listenerFactory: listenerFactory,
            clock: sigClock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, invalidLinks in
                    box.stateHistory.withLock { $0.append((token, state)) }
                    box.runner?.send(.listener(token: token, state, invalidLinks: invalidLinks))
                },
                onListenerFailed: { token in
                    box.runner?.send(.listenerFailed(token))
                },
                onBoundaryInvalidated: nil,
                onOffer: { linkID, ticket, peer, rev, session, boundary, sdp in
                    box.runner?.send(.offer(id: linkID, ticket: ticket, peer: peer, revision: rev, session: session, boundary: boundary, sdp: sdp))
                },
                onTicketCancelled: { linkID, ticket in
                    box.runner?.send(.cancelled(id: linkID, ticket: ticket))
                },
                onReplied: { linkID, ticket, result in
                    box.runner?.send(.replied(id: linkID, ticket: ticket, result))
                }
            )
        )

        let gatedDriver = GatedSignalingDriver(
            inner: ProductionReceiverSignalingDriver(listener: listener, executor: executor),
            gatedToken: 3
        )
        defer { gatedDriver.releaseGate() }

        let runner = ReceiverEffectRunner(
            signaling: gatedDriver,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        box.runner = runner
        defer {
            runner.shutdown()
            Task {
                await listener.stop()
                await executor.stop()
            }
        }

        // 1. Boot listener (token 1) and wait until listening with healthy identity.
        runner.sendSync(.credential(active: peerRevision))
        runner.sendSync(.boot(47_611))
        let listening1 = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }
        XCTAssertTrue(listening1)
        XCTAssertEqual(listenerFactory.allCreated.count, 1)

        let connBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.2", index: 11)

        // 2. Start a pending pairing exchange (PairInit -> PairResp, awaiting PairConfirmI).
        let issuedCode = try await executor.issuePairingCode()
        let pairClientStore = InMemoryPairingStore()
        let endpoint = try PairingEndpoint.parse("100.64.10.1:47611", allowDefaultPort: true)
        let pairClientCodec = CoreClientPairingCodec(
            localID: newPairPeerID,
            localName: "New iPad",
            endpoint: endpoint,
            code: issuedCode.code,
            store: pairClientStore,
            clock: sigClock
        )
        let pairInitOutbound = try await pairClientCodec.encodePairInit().get()
        let pairConn = FakePendingConn(boundary: connBoundary)
        listenerFactory.allCreated[0].inject(pairConn)
        pairConn.pushInbound(pairInitOutbound.frame)

        let gotPairResp = await waitUntil {
            pairConn.recordedWrites.contains { $0.rawType == FrameType.pairResp.rawValue }
        }
        XCTAssertTrue(gotPairResp, "Pairing exchange must reach pending state after PairResp")
        let pairRespFrame = try XCTUnwrap(pairConn.recordedWrites.first { $0.rawType == FrameType.pairResp.rawValue })

        // 3. Start a pending authenticated Offer (Hello -> Challenge -> Offer, held awaiting Answer commit).
        let sessionClientStore = InMemoryPairingStore()
        let macRecord = PeerRecord(id: localID, revision: peerRevision, name: "Mac", key: sharedKey, endpoint: "100.64.10.1:47611")!
        try sessionClientStore.replaceLocal(macRecord)
        let sessionClientCodec = CoreClientSessionCodec(localID: peerID, pinnedPeer: macRecord, store: sessionClientStore, clock: sigClock)
        let helloOutbound = try await sessionClientCodec.encodeHello().get()
        let offerConn = FakePendingConn(boundary: connBoundary)
        listenerFactory.allCreated[0].inject(offerConn)
        offerConn.pushInbound(helloOutbound.frame)

        let gotChallenge = await waitUntil {
            offerConn.recordedWrites.contains { $0.rawType == FrameType.challenge.rawValue }
        }
        XCTAssertTrue(gotChallenge)
        let challengeFrame = try XCTUnwrap(offerConn.recordedWrites.first { $0.rawType == FrameType.challenge.rawValue })
        _ = try await sessionClientCodec.verifyChallenge(challengeFrame, waitToken: helloOutbound.wait.token).get()

        let offerOutbound = try await sessionClientCodec.encodeOffer(session: UUID(), sdp: sampleSDP).get()
        offerConn.pushInbound(offerOutbound.frame)

        let offerHeld = await waitUntil { answerEntered.withLock { $0 } }
        XCTAssertTrue(offerHeld, "Authenticated Offer must be held pending Answer preparation")
        let ticketsBeforeReconcile = await listener.pendingTicketCount
        XCTAssertEqual(ticketsBeforeReconcile, 1)

        // 4. First non-stop reconcile (token 2) enters its Tailscale identity request and pauses there.
        runner.sendSync(.pathChanged)
        let enteredReconcile1 = await waitUntil { idProvider.hasEntered(call: 2) }
        XCTAssertTrue(enteredReconcile1)

        // 5. Second non-stop replacement reconcile (token 3) arrives while token 2 is inside its identity request,
        //    held just before `listener.reconcile(token: 3)` accepts the newer token.
        runner.sendSync(.pathChanged)
        let reachedToken3 = await waitUntil { gatedDriver.didReachGatedToken }
        XCTAssertTrue(reachedToken3)

        // Give any eager predecessor cancellation a window to misfire before token 3 enters the listener.
        try? await Task.sleep(for: .milliseconds(80))

        XCTAssertFalse(
            idProvider.wasCancelled(call: 2),
            "Non-stop replacement reconcile must NOT cancel its predecessor before listener accepts the newer token"
        )
        let validBeforeAccept = await listener.isBoundaryValid(connBoundary)
        XCTAssertTrue(validBeforeAccept, "Healthy identity must stay valid before newer reconcile token is accepted")
        XCTAssertFalse(pairConn.isClosedSnapshot, "Pending pairing connection must stay open")
        XCTAssertFalse(offerConn.isClosedSnapshot, "Pending Offer connection must stay open")
        let ticketsBeforeAccept = await listener.pendingTicketCount
        XCTAssertEqual(ticketsBeforeAccept, 1, "Pending Offer ticket must remain held")

        // 6. Now let token 3 enter `SignalingListener.beginReconcile(token: 3)`: it advances the generation first,
        //    then cancels token 2's identity request without invalidating the healthy identity.
        gatedDriver.releaseGate()

        let token2CancelledAndToken3Entered = await waitUntil(timeoutSeconds: 15.0) {
            idProvider.wasCancelled(call: 2) && idProvider.hasEntered(call: 3)
        }
        XCTAssertTrue(
            token2CancelledAndToken3Entered,
            "beginReconcile(token: 3) must advance generation, cancel token 2's identity request, and start token 3's request"
        )
        try? await Task.sleep(for: .milliseconds(40))

        let validWhileToken3InFlight = await listener.isBoundaryValid(connBoundary)
        XCTAssertTrue(validWhileToken3InFlight, "Cancelled predecessor must never invalidate healthy identity")
        XCTAssertFalse(pairConn.isClosedSnapshot, "Pending pairing connection must stay open after predecessor cancellation")
        XCTAssertFalse(offerConn.isClosedSnapshot, "Pending Offer connection must stay open after predecessor cancellation")
        let ticketsWhileToken3InFlight = await listener.pendingTicketCount
        XCTAssertEqual(ticketsWhileToken3InFlight, 1)

        // Complete token 3's identity request with the same healthy identity.
        idProvider.release(call: 3, with: healthyIdentity)
        let token3Reported = await waitUntil(timeoutSeconds: 15.0) {
            box.stateHistory.withLock { history in
                history.contains { tok, st in
                    guard tok == 3 else { return false }
                    if case .listening = st { return true }
                    return false
                }
            }
        }
        XCTAssertTrue(token3Reported, "Replacement reconcile (token 3) must report .listening")

        let sawUnavailable = box.stateHistory.withLock { history in
            history.contains { _, st in
                if case .unavailable = st { return true }
                return false
            }
        }
        XCTAssertFalse(sawUnavailable, "Cancelled predecessor must never report .unavailable")
        XCTAssertEqual(listenerFactory.allCreated.count, 1, "Unchanged target must keep listener generation 1 undisturbed")
        XCTAssertFalse(listenerFactory.allCreated[0].stopped)
        let validAfterToken3 = await listener.isBoundaryValid(connBoundary)
        XCTAssertTrue(validAfterToken3)

        // 7. Finish the pending Offer connection cleanly (signed Answer delivered and verified).
        answerCont.withLock { c -> CheckedContinuation<Result<Data, SignalFailure>, Never>? in let v = c; c = nil; return v }?.resume(returning: .success(answerSDP))

        let gotAnswer = await waitUntil(timeoutSeconds: 15.0) {
            offerConn.recordedWrites.contains { $0.rawType == FrameType.answer.rawValue }
        }
        XCTAssertTrue(gotAnswer, "Pending Offer connection must finish with a signed Answer")
        let answerFrame = try XCTUnwrap(offerConn.recordedWrites.first { $0.rawType == FrameType.answer.rawValue })
        let verifiedSDP = try await sessionClientCodec.verifyOfferReply(answerFrame, waitToken: offerOutbound.wait.token).get()
        XCTAssertEqual(verifiedSDP, answerSDP)

        // 8. Finish the pending pairing exchange cleanly (PairConfirmI -> PairConfirmR -> PairDone -> promoted).
        guard case let .sendAndContinue(confirmIFrame, confirmIWait) = await pairClientCodec.handleServerFrame(
            pairRespFrame,
            waitToken: pairInitOutbound.wait.token
        ) else {
            return XCTFail("Expected PairConfirmI after PairResp")
        }
        pairConn.pushInbound(confirmIFrame)

        let gotPairConfirmR = await waitUntil(timeoutSeconds: 15.0) {
            pairConn.recordedWrites.contains { $0.rawType == FrameType.pairConfirmR.rawValue }
        }
        XCTAssertTrue(gotPairConfirmR, "Pending pairing exchange must receive PairConfirmR")
        let pairConfirmRFrame = try XCTUnwrap(pairConn.recordedWrites.first { $0.rawType == FrameType.pairConfirmR.rawValue })

        guard case let .commitAndSendPairDone(_, pairDoneFrame) = await pairClientCodec.handleServerFrame(
            pairConfirmRFrame,
            waitToken: confirmIWait.token
        ) else {
            return XCTFail("Expected commitAndSendPairDone after PairConfirmR")
        }
        pairConn.pushInbound(pairDoneFrame)

        let pairingPromoted = await waitUntil(timeoutSeconds: 15.0) {
            guard let loaded = try? store.load() else { return false }
            return loaded.active.contains { $0.id == newPairPeerID && $0.name == "New iPad" }
        }
        XCTAssertTrue(pairingPromoted, "Pending pairing exchange must finish and promote the newly paired device")
    }

    /// Fake signaling driver that NEVER cancels any in-flight `reconcile` call on its own
    /// (neither on stop nor on a newer non-stop reconcile). Only Swift Task cancellation
    /// driven by `ReceiverEffectRunner` can end a hanging call.
    private final class NonCancellingFakeSignaling: ReceiverSignalingDriving, @unchecked Sendable {
        private struct State {
            var hangNonStop: Bool
            var enteredNonStopTokens: Set<UInt64> = []
            var cancelledNonStopTokens: Set<UInt64> = []
            var finishedNonStopTokens: Set<UInt64> = []
            var completedNonStopCount: Int = 0
            var stopTokens: [UInt64] = []
            var hangingContinuations: [UInt64: CheckedContinuation<Void, Never>] = [:]
            var finishWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
        }

        private let state: OSAllocatedUnfairLock<State>

        init(hangNonStop: Bool) {
            self.state = OSAllocatedUnfairLock(initialState: State(hangNonStop: hangNonStop))
        }

        func hasEnteredNonStop(token: UInt64) -> Bool {
            state.withLock { $0.enteredNonStopTokens.contains(token) }
        }

        func wasCancelledNonStop(token: UInt64) -> Bool {
            state.withLock { $0.cancelledNonStopTokens.contains(token) }
        }

        func hasFinishedNonStop(token: UInt64) -> Bool {
            state.withLock { $0.finishedNonStopTokens.contains(token) }
        }

        var completedNonStopCount: Int {
            state.withLock { $0.completedNonStopCount }
        }

        var observedStopTokens: [UInt64] {
            state.withLock { $0.stopTokens }
        }

        /// Teardown-only escape hatch so a failing test never leaks suspended tasks.
        func releaseAllHangingForTeardown() {
            let conts = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                let values = Array(s.hangingContinuations.values)
                s.hangingContinuations.removeAll()
                return values
            }
            for cont in conts {
                cont.resume()
            }
        }

        func waitUntilFinished(token: UInt64) async {
            await withCheckedContinuation { cont in
                let alreadyFinished = state.withLock { s -> Bool in
                    if s.finishedNonStopTokens.contains(token) {
                        return true
                    }
                    s.finishWaiters[token, default: []].append(cont)
                    return false
                }
                if alreadyFinished {
                    cont.resume()
                }
            }
        }

        func reconcile(token: UInt64, port: UInt16?, activeLinkBoundaries: [UUID: LinkBoundary]) async {
            guard port != nil else {
                // Intentionally does NOT cancel any hanging non-stop call.
                state.withLock { $0.stopTokens.append(token) }
                return
            }

            let shouldHang = state.withLock { s -> Bool in
                s.enteredNonStopTokens.insert(token)
                return s.hangNonStop
            }

            if shouldHang {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let alreadyCancelled = state.withLock { s -> Bool in
                            if Task.isCancelled || s.cancelledNonStopTokens.contains(token) {
                                s.cancelledNonStopTokens.insert(token)
                                return true
                            }
                            s.hangingContinuations[token] = cont
                            return false
                        }
                        if alreadyCancelled {
                            cont.resume()
                        }
                    }
                } onCancel: {
                    let cont = state.withLock { s -> CheckedContinuation<Void, Never>? in
                        s.cancelledNonStopTokens.insert(token)
                        return s.hangingContinuations.removeValue(forKey: token)
                    }
                    cont?.resume()
                }
            }

            let finishWaiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.finishedNonStopTokens.insert(token)
                s.completedNonStopCount += 1
                return s.finishWaiters.removeValue(forKey: token) ?? []
            }
            for waiter in finishWaiters {
                waiter.resume()
            }
        }

        func commitAnswer(
            linkID: UUID,
            ticket: UUID,
            session: UUID,
            sdp: Data,
            commit: @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
        ) async -> Result<Void, SignalFailure> {
            .failure(.cancelled)
        }

        func reject(
            linkID: UUID,
            ticket: UUID,
            session: UUID,
            reply: NonAnswerReply
        ) async -> Result<Void, SignalFailure> {
            .success(())
        }

        func cancelAllPairing() async {}
    }

    #if DEBUG
    /// Regression (a): sleep while a reconcile hangs cancels its runner task at once, even when
    /// the signaling driver itself cancels nothing.
    func testListenTaskCancelledImmediatelyOnSleepWhileReconcileHangs() async {
        let signaling = NonCancellingFakeSignaling(hangNonStop: true)
        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: FakeReceiverRTCLinkFactory(),
            router: FakePlayoutRouter(),
            output: FakeReceiverOutput(),
            clock: FakeReceiverClock(startMs: 1_000),
            alarmScheduler: FakeReceiverAlarmScheduler()
        )
        defer {
            runner.setDebugListenTaskStoreHooks()
            runner.shutdown()
            signaling.releaseAllHangingForTeardown()
        }

        let storedTokens = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])
        runner.setDebugListenTaskStoreHooks(afterStore: { token in
            storedTokens.withLock { _ = $0.insert(token) }
        })

        runner.sendSync(.boot(47_611))
        let enteredAndStored = await waitUntil(timeoutSeconds: 15.0) {
            signaling.hasEnteredNonStop(token: 1) && storedTokens.withLock { $0.contains(1) }
        }
        XCTAssertTrue(enteredAndStored)
        XCTAssertFalse(signaling.wasCancelledNonStop(token: 1))

        runner.sendSync(.sleep)

        let cancelledAtOnce = await waitUntil(timeoutSeconds: 15.0) {
            signaling.wasCancelledNonStop(token: 1) && signaling.hasFinishedNonStop(token: 1)
        }
        XCTAssertTrue(cancelledAtOnce, "Sleep must cancel the hanging reconcile task in the runner at once")

        let stopObserved = await waitUntil(timeoutSeconds: 15.0) {
            signaling.observedStopTokens.contains(2)
        }
        XCTAssertTrue(stopObserved)
        XCTAssertEqual(runner.testingActiveListenTaskCount, 0)
    }

    /// Regression (b): quit (`shutdown()`) and `deinit` invalidation while a reconcile hangs cancel
    /// its runner task at once, even when the signaling driver itself cancels nothing.
    func testListenTaskCancelledImmediatelyOnQuitWhileReconcileHangs() async {
        // 1. Explicit quit via `shutdown()`.
        do {
            let signaling = NonCancellingFakeSignaling(hangNonStop: true)
            let runner = ReceiverEffectRunner(
                signaling: signaling,
                rtcFactory: FakeReceiverRTCLinkFactory(),
                router: FakePlayoutRouter(),
                output: FakeReceiverOutput(),
                clock: FakeReceiverClock(startMs: 1_000),
                alarmScheduler: FakeReceiverAlarmScheduler()
            )
            defer {
                runner.setDebugListenTaskStoreHooks()
                runner.shutdown()
                signaling.releaseAllHangingForTeardown()
            }

            let storedTokens = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])
            runner.setDebugListenTaskStoreHooks(afterStore: { token in
                storedTokens.withLock { _ = $0.insert(token) }
            })

            runner.sendSync(.boot(47_611))
            let enteredAndStored = await waitUntil(timeoutSeconds: 15.0) {
                signaling.hasEnteredNonStop(token: 1) && storedTokens.withLock { $0.contains(1) }
            }
            XCTAssertTrue(enteredAndStored)
            XCTAssertFalse(signaling.wasCancelledNonStop(token: 1))

            _ = runner.shutdown()

            let cancelledAtOnce = await waitUntil(timeoutSeconds: 15.0) {
                signaling.wasCancelledNonStop(token: 1) && signaling.hasFinishedNonStop(token: 1)
            }
            XCTAssertTrue(cancelledAtOnce, "Quit (shutdown) must cancel the hanging reconcile task in the runner at once")
            XCTAssertEqual(runner.testingActiveListenTaskCount, 0)
        }

        // 2. Implicit invalidation via `deinit`.
        do {
            let signaling = NonCancellingFakeSignaling(hangNonStop: true)
            defer { signaling.releaseAllHangingForTeardown() }

            let storedTokens = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])
            var runner: ReceiverEffectRunner? = ReceiverEffectRunner(
                signaling: signaling,
                rtcFactory: FakeReceiverRTCLinkFactory(),
                router: FakePlayoutRouter(),
                output: FakeReceiverOutput(),
                clock: FakeReceiverClock(startMs: 1_000),
                alarmScheduler: FakeReceiverAlarmScheduler()
            )
            runner?.setDebugListenTaskStoreHooks(afterStore: { token in
                storedTokens.withLock { _ = $0.insert(token) }
            })
            runner?.sendSync(.boot(47_611))
            let enteredAndStored = await waitUntil(timeoutSeconds: 15.0) {
                signaling.hasEnteredNonStop(token: 1) && storedTokens.withLock { $0.contains(1) }
            }
            XCTAssertTrue(enteredAndStored)
            XCTAssertFalse(signaling.wasCancelledNonStop(token: 1))

            runner = nil

            let cancelledOnDeinit = await waitUntil(timeoutSeconds: 15.0) {
                signaling.wasCancelledNonStop(token: 1) && signaling.hasFinishedNonStop(token: 1)
            }
            XCTAssertTrue(cancelledOnDeinit, "Runner invalidation on deinit must cancel the hanging reconcile task at once")
        }
    }

    /// Regression (c): a stop arriving between reservation and storing clears the reservation and
    /// causes storing to cancel the hanging reconcile task without inserting it.
    func testListenTaskCancelledWhenStopArrivesBetweenReservationAndStoring() async {
        let signaling = NonCancellingFakeSignaling(hangNonStop: true)
        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: FakeReceiverRTCLinkFactory(),
            router: FakePlayoutRouter(),
            output: FakeReceiverOutput(),
            clock: FakeReceiverClock(startMs: 1_000),
            alarmScheduler: FakeReceiverAlarmScheduler()
        )

        let gateState = OSAllocatedUnfairLock<(entered: Bool, released: Bool, continuation: CheckedContinuation<Void, Never>?)>(
            initialState: (false, false, nil)
        )
        let releaseGate: @Sendable () -> Void = {
            let cont = gateState.withLock { s -> CheckedContinuation<Void, Never>? in
                s.released = true
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume()
        }

        defer {
            releaseGate()
            runner.setDebugListenTaskStoreHooks()
            runner.shutdown()
            signaling.releaseAllHangingForTeardown()
        }

        let afterStoreSnapshot = OSAllocatedUnfairLock<(fired: Bool, cancelledAtAfterStore: Bool, countAtAfterStore: Int)>(
            initialState: (false, false, -1)
        )

        runner.setDebugListenTaskStoreHooks(
            beforeStore: { token in
                guard token == 1 else { return }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let alreadyReleased = gateState.withLock { s -> Bool in
                        s.entered = true
                        if s.released { return true }
                        s.continuation = cont
                        return false
                    }
                    if alreadyReleased {
                        cont.resume()
                    }
                }
            },
            afterStore: { [weak runner] token in
                guard token == 1 else { return }
                let cancelledNow = signaling.wasCancelledNonStop(token: 1)
                let countNow = runner?.testingActiveListenTaskCount ?? -1
                afterStoreSnapshot.withLock {
                    $0 = (true, cancelledNow, countNow)
                }
            }
        )

        runner.sendSync(.boot(47_611))

        let pausedBetweenReserveAndStore = await waitUntil(timeoutSeconds: 15.0) {
            gateState.withLock { $0.entered } && signaling.hasEnteredNonStop(token: 1)
        }
        XCTAssertTrue(pausedBetweenReserveAndStore)

        // Before the stop, the reservation slot MUST be present in the runner's collection.
        XCTAssertEqual(
            runner.testingActiveListenTaskCount,
            1,
            "Reservation must be stored before the task handle is written (fails if dictionary subscript assigns nil)"
        )
        XCTAssertFalse(signaling.wasCancelledNonStop(token: 1))

        // Stop arrives between reservation and storing: clears reservation; task cannot be cancelled until store checks it.
        runner.sendSync(.sleep)
        XCTAssertEqual(runner.testingActiveListenTaskCount, 0, "Stop must clear the reserved entry")
        XCTAssertFalse(signaling.wasCancelledNonStop(token: 1))

        // Release consumer loop to run the store check.
        releaseGate()

        let cancelledAndFinished = await waitUntil(timeoutSeconds: 15.0) {
            afterStoreSnapshot.withLock { $0.fired }
                && signaling.wasCancelledNonStop(token: 1)
                && signaling.hasFinishedNonStop(token: 1)
        }
        XCTAssertTrue(cancelledAndFinished, "Storing after a stop cleared the reservation must cancel the hanging task")

        let snap = afterStoreSnapshot.withLock { $0 }
        XCTAssertEqual(snap.countAtAfterStore, 0, "Task cancelled at store time must never be stored in activeListenTasks")
        XCTAssertTrue(snap.cancelledAtAfterStore, "Store check itself must cancel the task before subsequent stream commands")

        let stopObserved = await waitUntil(timeoutSeconds: 15.0) {
            signaling.observedStopTokens.contains(2)
        }
        XCTAssertTrue(stopObserved)
        XCTAssertEqual(runner.testingActiveListenTaskCount, 0)
    }

    /// Regression (d) + early-completion order: when a task finishes before storing, it is never
    /// leaked into the collection, and after 1,000 finished reconciles the collection is empty.
    func testActiveListenTasksEmptyAfterEarlyCompletionAndOneThousandFinishedReconciles() async {
        // 1. Task ends BEFORE it is stored -> store check must not insert or leak the finished task.
        do {
            let signaling = NonCancellingFakeSignaling(hangNonStop: false)
            let runner = ReceiverEffectRunner(
                signaling: signaling,
                rtcFactory: FakeReceiverRTCLinkFactory(),
                router: FakePlayoutRouter(),
                output: FakeReceiverOutput(),
                clock: FakeReceiverClock(startMs: 1_000),
                alarmScheduler: FakeReceiverAlarmScheduler()
            )

            let gateState = OSAllocatedUnfairLock<(entered: Bool, released: Bool, continuation: CheckedContinuation<Void, Never>?)>(
                initialState: (false, false, nil)
            )
            let releaseGate: @Sendable () -> Void = {
                let cont = gateState.withLock { s -> CheckedContinuation<Void, Never>? in
                    s.released = true
                    let c = s.continuation
                    s.continuation = nil
                    return c
                }
                cont?.resume()
            }
            defer {
                releaseGate()
                runner.setDebugListenTaskStoreHooks()
                runner.shutdown()
            }

            let storedTokens = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])
            runner.setDebugListenTaskStoreHooks(
                beforeStore: { token in
                    guard token == 1 else { return }
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let alreadyReleased = gateState.withLock { s -> Bool in
                            s.entered = true
                            if s.released { return true }
                            s.continuation = cont
                            return false
                        }
                        if alreadyReleased {
                            cont.resume()
                        }
                    }
                },
                afterStore: { token in
                    storedTokens.withLock { _ = $0.insert(token) }
                }
            )

            runner.sendSync(.boot(47_611))
            let finishedBeforeStore = await waitUntil(timeoutSeconds: 15.0) {
                gateState.withLock { $0.entered }
                    && signaling.hasFinishedNonStop(token: 1)
                    && runner.testingActiveListenTaskCount == 0
            }
            XCTAssertTrue(finishedBeforeStore, "Task should finish and remove its reservation while store is paused")

            releaseGate()
            let afterStoreDone = await waitUntil(timeoutSeconds: 15.0) {
                storedTokens.withLock { $0.contains(1) }
            }
            XCTAssertTrue(afterStoreDone)
            XCTAssertEqual(runner.testingActiveListenTaskCount, 0, "Store after task completion must not re-insert or leak")
            XCTAssertFalse(signaling.wasCancelledNonStop(token: 1))
        }

        // 2. 1,000 finished reconciles leave the collection empty.
        do {
            let signaling = NonCancellingFakeSignaling(hangNonStop: false)
            let runner = ReceiverEffectRunner(
                signaling: signaling,
                rtcFactory: FakeReceiverRTCLinkFactory(),
                router: FakePlayoutRouter(),
                output: FakeReceiverOutput(),
                clock: FakeReceiverClock(startMs: 1_000),
                alarmScheduler: FakeReceiverAlarmScheduler()
            )
            defer {
                runner.setDebugListenTaskStoreHooks()
                runner.shutdown()
            }

            let lastStoredToken = OSAllocatedUnfairLock<UInt64>(initialState: 0)
            runner.setDebugListenTaskStoreHooks(afterStore: { token in
                lastStoredToken.withLock { if token > $0 { $0 = token } }
            })

            runner.sendSync(.boot(47_611))
            await signaling.waitUntilFinished(token: 1)

            for expectedToken in UInt64(2)...UInt64(1_000) {
                runner.sendSync(.pathChanged)
                await signaling.waitUntilFinished(token: expectedToken)
            }

            let drained = await waitUntil(timeoutSeconds: 15.0) {
                lastStoredToken.withLock { $0 >= 1_000 } && runner.testingActiveListenTaskCount == 0
            }
            XCTAssertTrue(drained)
            XCTAssertEqual(signaling.completedNonStopCount, 1_000)
            XCTAssertEqual(runner.testingActiveListenTaskCount, 0, "Collection must be empty after 1,000 finished reconciles")
        }
    }

    /// Newer non-stop replacement order: a newer non-stop reconcile does NOT cancel its predecessor
    /// in the runner, both tasks remain tracked while in flight, and a subsequent sleep cancels both.
    func testNewerNonStopReplacementKeepsPredecessorTrackedAndSleepCancelsBoth() async {
        let signaling = NonCancellingFakeSignaling(hangNonStop: true)
        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: FakeReceiverRTCLinkFactory(),
            router: FakePlayoutRouter(),
            output: FakeReceiverOutput(),
            clock: FakeReceiverClock(startMs: 1_000),
            alarmScheduler: FakeReceiverAlarmScheduler()
        )
        defer {
            runner.setDebugListenTaskStoreHooks()
            runner.shutdown()
            signaling.releaseAllHangingForTeardown()
        }

        let storedTokens = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])
        runner.setDebugListenTaskStoreHooks(afterStore: { token in
            storedTokens.withLock { _ = $0.insert(token) }
        })

        runner.sendSync(.boot(47_611))
        let firstRunning = await waitUntil(timeoutSeconds: 15.0) {
            signaling.hasEnteredNonStop(token: 1) && storedTokens.withLock { $0.contains(1) }
        }
        XCTAssertTrue(firstRunning)
        XCTAssertEqual(runner.testingActiveListenTaskCount, 1)

        // Newer non-stop replacement arrives while token 1 is hanging.
        runner.sendSync(.pathChanged)
        let secondRunning = await waitUntil(timeoutSeconds: 15.0) {
            signaling.hasEnteredNonStop(token: 2) && storedTokens.withLock { $0.contains(2) }
        }
        XCTAssertTrue(secondRunning)
        XCTAssertFalse(signaling.wasCancelledNonStop(token: 1), "Non-stop replacement must not cancel predecessor in the runner")
        XCTAssertFalse(signaling.wasCancelledNonStop(token: 2))
        XCTAssertEqual(runner.testingActiveListenTaskCount, 2, "Both in-flight non-stop reconcile tasks must stay tracked")

        // Sleep cancels BOTH tracked tasks at once.
        runner.sendSync(.sleep)
        let bothCancelled = await waitUntil(timeoutSeconds: 15.0) {
            signaling.wasCancelledNonStop(token: 1)
                && signaling.hasFinishedNonStop(token: 1)
                && signaling.wasCancelledNonStop(token: 2)
                && signaling.hasFinishedNonStop(token: 2)
        }
        XCTAssertTrue(bothCancelled, "Sleep must cancel both tracked non-stop reconcile tasks at once")

        let stopObserved = await waitUntil(timeoutSeconds: 15.0) {
            signaling.observedStopTokens.contains(3)
        }
        XCTAssertTrue(stopObserved)
        XCTAssertEqual(runner.testingActiveListenTaskCount, 0)
    }
    #endif

    #if DEBUG
    func testDebugUnixControlServerEnforcesPrivateDirSafeUnlinkPermissionsTimeoutAndScreenshotScope() async throws {
        // Keep path short so `sockaddr_un.sun_path` (<104 bytes) always fits.
        let root = URL(fileURLWithPath: "/tmp/mlctl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. World/group-accessible directory (0755) must be rejected.
        let insecureDir = root.appendingPathComponent("open")
        try FileManager.default.createDirectory(at: insecureDir, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(insecureDir.path, 0o755), 0)
        let insecureServer = DebugUnixControlServer(socketPath: insecureDir.appendingPathComponent("ctl.sock").path) { _ in
            Data("{\"ok\":true}\n".utf8)
        }
        if case .failure(.insecureParentDirectory) = insecureServer.startSync() {} else {
            XCTFail("Expected .insecureParentDirectory for 0755 dir")
        }

        // 2. Private owned directory (0700) succeeds, sets 0600 on socket, and refuses to unlink regular files.
        let privDir = root.appendingPathComponent("priv")
        try FileManager.default.createDirectory(at: privDir, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(privDir.path, 0o700), 0)

        let existingFile = privDir.appendingPathComponent("keep.txt")
        try Data("precious".utf8).write(to: existingFile)
        let badUnlinkServer = DebugUnixControlServer(socketPath: existingFile.path) { _ in Data("{\"ok\":true}\n".utf8) }
        if case .failure(.existingPathNotOwnedSocket) = badUnlinkServer.startSync() {} else {
            XCTFail("Expected .existingPathNotOwnedSocket for regular file")
        }
        XCTAssertEqual(try Data(contentsOf: existingFile), Data("precious".utf8))

        // 3. Valid socket binds with mode 0600, authenticates same-UID client, and bounds idle client read time.
        let sockPath = privDir.appendingPathComponent("ctl.sock").path
        let server = DebugUnixControlServer(socketPath: sockPath, maxConcurrentClients: 2, ioTimeoutSeconds: 0.25) { _ in
            Data("{\"ok\":true}\n".utf8)
        }
        if case .success = server.startSync() {} else {
            XCTFail("Expected .success for private 0700 dir")
        }
        defer { server.stopSync() }

        var st = stat()
        XCTAssertEqual(Darwin.lstat(sockPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // Connect an idle client that never sends newline; it must time out and release quickly!
        let idleFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(idleFD, 0)
        defer { Darwin.close(idleFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: CChar.self, repeating: 0)
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(idleFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connectRC, 0)
        let droppedAfterTimeout = await waitUntil(timeoutSeconds: 15.0) { server.activeClientCount == 0 }
        XCTAssertTrue(droppedAfterTimeout, "Idle client must be disconnected after ioTimeoutSeconds")

        // 4. Screenshot path validator restricts outputs strictly inside designated directory.
        let shotsDir = root.appendingPathComponent("shots")
        try FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)
        XCTAssertNil(DebugScreenshotPathValidator.validatedOutputURL(requestedPath: shotsDir.appendingPathComponent("a.png").path, allowedDirectoryPath: nil))
        XCTAssertNil(DebugScreenshotPathValidator.validatedOutputURL(requestedPath: root.appendingPathComponent("escape.png").path, allowedDirectoryPath: shotsDir.path))
        XCTAssertNil(DebugScreenshotPathValidator.validatedOutputURL(requestedPath: shotsDir.path + "/../escape.png", allowedDirectoryPath: shotsDir.path))
        XCTAssertNil(DebugScreenshotPathValidator.validatedOutputURL(requestedPath: shotsDir.appendingPathComponent("not-png.txt").path, allowedDirectoryPath: shotsDir.path))
        XCTAssertNotNil(DebugScreenshotPathValidator.validatedOutputURL(requestedPath: shotsDir.appendingPathComponent("ok.png").path, allowedDirectoryPath: shotsDir.path))

        // 5. Shutdown while a client handler is suspended keeps FD registered until the task
        //    reaches its deferred close (sole close ownership; never closes FD out from under active task).
        let handlerEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseHandler = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let shutSockPath = privDir.appendingPathComponent("shut.sock").path
        let shutServer = DebugUnixControlServer(socketPath: shutSockPath, maxConcurrentClients: 2, ioTimeoutSeconds: 5.0) { _ in
            await withCheckedContinuation { cont in
                releaseHandler.withLock { $0 = cont }
                handlerEntered.withLock { $0 = true }
            }
            return Data("{\"ok\":true}\n".utf8)
        }
        if case .success = shutServer.startSync() {} else {
            XCTFail("Expected .success for shutdown test server")
        }
        let clientFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(clientFD, 0)
        defer { Darwin.close(clientFD) }
        var shutAddr = sockaddr_un()
        shutAddr.sun_family = sa_family_t(AF_UNIX)
        let shutBytes = Array(shutSockPath.utf8)
        withUnsafeMutableBytes(of: &shutAddr.sun_path) { raw in
            raw.initializeMemory(as: CChar.self, repeating: 0)
            for (i, b) in shutBytes.enumerated() { raw[i] = b }
        }
        let shutConnRC = withUnsafePointer(to: &shutAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(clientFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(shutConnRC, 0)
        let reqBytes = Array("{\"cmd\":\"ping\"}\n".utf8)
        _ = reqBytes.withUnsafeBufferPointer { Darwin.write(clientFD, $0.baseAddress!, $0.count) }
        let enteredHandler = await waitUntil(timeoutSeconds: 15.0) { handlerEntered.withLock { $0 } }
        XCTAssertTrue(enteredHandler)

        // Stop server while client task is still alive inside handler: FD remains registered until task exits!
        shutServer.stopSync()
        XCTAssertEqual(shutServer.activeClientCount, 1, "FD must remain registered until client task executes its deferred close")

        // Resume handler: task observes cancellation, exits, unregisters, and performs sole close.
        releaseHandler.withLock { c -> CheckedContinuation<Void, Never>? in let v = c; c = nil; return v }?.resume()
        let closedByTask = await waitUntil(timeoutSeconds: 15.0) { shutServer.activeClientCount == 0 }
        XCTAssertTrue(closedByTask, "Client task must perform sole final close and unregister")
    }
    #endif

    #if DEBUG
    func testOutputSampleAnalyzerTripleBufferRemainsRaceFreeWhenReaderIsDescheduled() {
        let clock = FakeReceiverClock(startMs: 1_000)
        let probe = DebugOutputAudioProbe()
        let analyzer = OutputSampleAnalyzer(clock: clock, debugObserver: probe)
        analyzer.setOnDevice(true, sampleRate: 48_000)

        let stopWriter = OSAllocatedUnfairLock<Bool>(initialState: false)
        let writerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            let format = PCMFormat(sampleRate: 48_000, channels: 2)
            let frames = 480
            var buf = [Int16](repeating: 0, count: frames * 2)
            var phase = 0.0
            let step = 2.0 * .pi * 440.0 / 48_000.0
            while !stopWriter.withLock({ $0 }) {
                for i in 0..<frames {
                    let s = Int16(clamping: Int(llround(sin(phase) * 8192.0)))
                    buf[i * 2] = s
                    buf[i * 2 + 1] = s
                    phase += step
                    if phase >= 2.0 * .pi { phase -= 2.0 * .pi }
                }
                buf.withUnsafeBufferPointer { ptr in
                    analyzer.recordOnAudioThread(samples: ptr.baseAddress!, frames: frames, format: format)
                }
            }
            writerDone.signal()
        }

        // Wait until at least 6 analysis buffers are observed AND the writer has lapped the triple buffer.
        let deadline = Date().addingTimeInterval(15.0)
        var observedPitches: [Double] = []
        while Date() < deadline && (observedPitches.count < 6 || probe.droppedAnalysisBuffers == 0) {
            // Artificially deschedule reader for 20 ms while holding the claimed slot;
            // producer blasts thousands of frames (>100 ms worth) concurrently and must never overwrite it!
            if let pitch = probe.computeDominantPitchHz(sampleRate: 48_000, testingMidReadDelayMs: 20) {
                observedPitches.append(pitch)
            } else {
                usleep(2_000)
            }
        }

        stopWriter.withLock { $0 = true }
        XCTAssertEqual(writerDone.wait(timeout: .now() + .seconds(15)), .success)

        XCTAssertGreaterThanOrEqual(observedPitches.count, 5)
        for pitch in observedPitches {
            XCTAssertEqual(pitch, 440.0, accuracy: 1.5, "Descheduled reader observed corrupted pitch \(pitch) Hz")
        }
        XCTAssertGreaterThan(probe.droppedAnalysisBuffers, 0)
    }
    #endif

    func testDefinitiveShutdownReturnsFreshTokenAboveSleepAndIgnoresLateCallbacks() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }
        let linkID = UUID()
        runner.sendSync(.offer(id: linkID, ticket: UUID(), peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP))
        _ = await waitUntil { runner.currentSnapshot().machine.state.staged?.committed == true }

        // Definitive shutdown steps `.shutdown` and returns BOTH listenerToken and a strictly fresher outputStopToken.
        let tokens = try XCTUnwrap(runner.shutdown())
        let maxIssuedCmdToken = output.commands.map(\.token).max() ?? 0
        XCTAssertGreaterThan(tokens.outputStopToken, maxIssuedCmdToken, "Definitive shutdown outputStopToken must exceed the shutdown output command token")
        XCTAssertGreaterThan(tokens.listenerToken, 1, "Shutdown listenerToken must advance past active listener token")
        XCTAssertTrue(runner.currentSnapshot().machine.state.isShutdown)

        // Second shutdown is idempotent and returns nil.
        XCTAssertNil(runner.shutdown())

        // Late callbacks after shutdown must be ignored cleanly.
        let cmdsBefore = output.commands.count
        output.emitDeviceReturned()
        runner.send(.wake)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(output.commands.count, cmdsBefore)
    }

    @MainActor
    func testLatestSnapshotCoalescerDropsStaleGenerationsAndCoalescesBursts() async throws {
        var delivered: [UInt64] = []
        let coalescer = LatestSnapshotCoalescer<UInt64> { val in
            delivered.append(val)
        }
        // Publish a burst of 10 increasing generations plus a stale out-of-order generation (3).
        for gen: UInt64 in 1...10 {
            coalescer.publish(generation: gen, snapshot: gen)
        }
        coalescer.publish(generation: 3, snapshot: 3)

        let reachedTen = await waitUntilMain { delivered.last == 10 }
        XCTAssertTrue(reachedTen)
        XCTAssertEqual(delivered.last, 10)
        XCTAssertFalse(delivered.contains(3) && delivered.last == 3, "Stale generation must never overwrite newer snapshot")
        coalescer.stop()
    }

    func testRejectedOffersDoNotLeakLinksOrPendingTickets() async throws {
        let revision = UUID()
        let wrongRevision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        // Send 100 rejected offers (wrong revision -> `.notRecognised`).
        for _ in 0..<100 {
            runner.sendSync(.offer(
                id: UUID(),
                ticket: UUID(),
                peer: peerID,
                revision: wrongRevision,
                session: UUID(),
                boundary: boundary,
                sdp: sampleSDP
            ))
        }
        let allRejected = await waitUntil { signaling.rejectedReplies.count == 100 }
        XCTAssertTrue(allRejected)
        XCTAssertEqual(runner.testingActiveLinkEntryCount, 0, "Rejected offers must never create active link entries")
        XCTAssertEqual(runner.testingPendingTicketCount, 0, "Rejected offers must clear pending ticket metadata")
        #if DEBUG
        XCTAssertEqual(runner.testingDebugStageTimingEntryCount, 0, "Rejected offers must never leak debugStageTimingsByLink entries")
        #endif

        // Now admit one valid offer and send 50 busy/concurrent rejected offers while it is answering.
        let validID = UUID()
        runner.sendSync(.offer(
            id: validID,
            ticket: UUID(),
            peer: peerID,
            revision: revision,
            session: UUID(),
            boundary: boundary,
            sdp: sampleSDP
        ))
        let admitted = await waitUntil { runner.testingActiveLinkEntryCount == 1 }
        XCTAssertTrue(admitted)
        // Fire 50 more offers with wrong revision and pathChanged while active link exists.
        for _ in 0..<50 {
            runner.sendSync(.offer(
                id: UUID(),
                ticket: UUID(),
                peer: peerID,
                revision: wrongRevision,
                session: UUID(),
                boundary: boundary,
                sdp: sampleSDP
            ))
        }
        let all150Rejected = await waitUntil { signaling.rejectedReplies.count == 150 }
        XCTAssertTrue(all150Rejected)
        XCTAssertEqual(runner.testingActiveLinkEntryCount, 1, "Only the admitted link should exist in runner.links")
        XCTAssertEqual(runner.testingPendingTicketCount, 0)
        #if DEBUG
        XCTAssertEqual(runner.testingDebugStageTimingEntryCount, 1, "Only the admitted link should have a debugStageTimingsByLink entry")
        #endif

        // pathChanged must only touch the 1 live link.
        let link = try XCTUnwrap(rtcFactory.createdLinks.last)
        let beforeRecheck = link.recheckBoundaryCalls
        runner.sendSync(.pathChanged)
        XCTAssertEqual(link.recheckBoundaryCalls, beforeRecheck + 1)

        runner.shutdown()
        XCTAssertEqual(runner.testingActiveLinkEntryCount, 0)
        XCTAssertEqual(runner.testingPendingTicketCount, 0)
        #if DEBUG
        XCTAssertEqual(runner.testingDebugStageTimingEntryCount, 0, "Shutdown must clear all debug stage timing entries")
        #endif
    }

    func testExportedDiagnosticsRedactsNetworkIdentifiersRevisionsAndRawLinkUUIDs() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        let linkID = UUID()
        runner.sendSync(.offer(
            id: linkID,
            ticket: UUID(),
            peer: peerID,
            revision: revision,
            session: UUID(),
            boundary: boundary,
            sdp: sampleSDP
        ))
        _ = await waitUntil { runner.currentSnapshot().machine.state.staged?.committed == true }
        runner.sendSync(.output(token: runner.currentSnapshot().machine.state.outputToken, .failed("secret-device-path-xyz")))

        let exported = runner.diagnosticsSnapshot().exportText()
        XCTAssertTrue(exported.contains("listener: listening"))
        XCTAssertTrue(exported.contains("output: failed"))
        XCTAssertTrue(exported.contains("link-1"))
        XCTAssertFalse(exported.contains("100.64.10.1"), "Exported diagnostics must not expose Tailscale IPv4")
        XCTAssertFalse(exported.contains("47611"), "Exported diagnostics must not expose listener port")
        XCTAssertFalse(exported.contains("index: 11"), "Exported diagnostics must not expose interface index")
        XCTAssertFalse(exported.contains(String(linkID.uuidString.prefix(8))), "Exported diagnostics must not expose raw link UUID")
        XCTAssertFalse(exported.contains(String(revision.uuidString.prefix(8))), "Exported diagnostics must not expose credential revision")
        XCTAssertFalse(exported.contains("secret-device-path-xyz"), "Exported diagnostics must not expose raw OutputState error text")
    }

    func testKeptCallbackFromClosedLinkDoesNotAffectReplacementLink() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        // Link A becomes active and routed.
        let linkAID = UUID()
        runner.sendSync(.offer(id: linkAID, ticket: UUID(), peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP))
        let stagedA = await waitUntil { runner.currentSnapshot().machine.state.staged?.committed == true }
        XCTAssertTrue(stagedA)
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        // Keep the exact callback closure reference BEFORE link A closes!
        let keptCallbackFromLinkA = try XCTUnwrap(linkA.onEvent)

        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        linkA.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        linkA.emit(.packets(5))
        let routedA = await waitUntil { runner.currentSnapshot().machine.routedLinkID == linkAID }
        XCTAssertTrue(routedA)

        // Replacement link B takes over and closes link A.
        let linkBID = UUID()
        runner.sendSync(.offer(id: linkBID, ticket: UUID(), peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP))
        let stagedB = await waitUntil { runner.currentSnapshot().machine.state.staged?.id == linkBID && runner.currentSnapshot().machine.state.staged?.committed == true }
        XCTAssertTrue(stagedB)
        let linkB = try XCTUnwrap(rtcFactory.link(for: linkBID))
        linkB.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkB.emit(.channelOpen)
        _ = await waitUntil { !linkB.sentControls.isEmpty }
        linkB.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        linkB.emit(.packets(10))
        let routedB = await waitUntil { runner.currentSnapshot().machine.routedLinkID == linkBID }
        XCTAssertTrue(routedB)

        // Directly invoke the KEPT callback from closed link A with destructive events!
        keptCallbackFromLinkA(.closed(.boundaryViolation))
        keptCallbackFromLinkA(.control(.bye(seq: 99, reason: "stopped")))
        keptCallbackFromLinkA(.packets(9_999))
        keptCallbackFromLinkA(.transport(iceConnected: false, dtlsConnected: false, selected: nil))
        try? await Task.sleep(for: .milliseconds(50))

        // Link B must remain active, routed, and uncorrupted!
        let snapAfter = runner.currentSnapshot()
        XCTAssertEqual(snapAfter.machine.routedLinkID, linkBID)
        XCTAssertEqual(snapAfter.machine.state.active?.id, linkBID)
        XCTAssertEqual(snapAfter.machine.state.active?.rx, 10)
        XCTAssertEqual(snapAfter.machine.state.violations, 0)
        XCTAssertTrue(linkB.closedReasons.isEmpty)
    }

    #if DEBUG
    func testDebugChirpDetectorRecoversExactOnsetsForAllFourTemplates() {
        let sampleRate = 48_000.0
        let detector = DebugChirpDetector()
        detector.enableForTesting()

        let rawTemplates = MacDebugChirpTemplates.templateFrequenciesHz.map { (f0, f1) -> [Int16] in
            let count = 1_920
            let fade = 96
            let dur = Double(count) / sampleRate
            return (0..<count).map { n in
                let t = Double(n) / sampleRate
                let phase = 2.0 * Double.pi * (f0 * t + 0.5 * (f1 - f0) * t * t / dur)
                let env: Double
                if n < fade {
                    env = 0.5 * (1.0 - cos(Double.pi * Double(n) / Double(fade)))
                } else if n >= count - fade {
                    env = 0.5 * (1.0 - cos(Double.pi * Double(count - 1 - n) / Double(fade)))
                } else {
                    env = 1.0
                }
                return Int16(clamping: Int(llround(sin(phase) * env * 12_000.0)))
            }
        }

        // Synthesize 6 seconds of stereo Int16 audio containing all 4 chirps at known non-chunk-aligned offsets.
        let totalSamples = Int(sampleRate * 6.0)
        var stereo = [Int16](repeating: 0, count: totalSamples * 2)
        let expectedOnsets: [(templateID: Int, sampleOffset: Int)] = [
            (0, 9_731),
            (1, 72_115),
            (2, 144_290),
            (3, 215_903),
        ]
        for item in expectedOnsets {
            let tmpl = rawTemplates[item.templateID]
            for i in 0..<tmpl.count {
                let s = tmpl[i]
                stereo[(item.sampleOffset + i) * 2] = s
                stereo[(item.sampleOffset + i) * 2 + 1] = s
            }
        }

        let baseHostNs: UInt64 = 10_000_000_000
        let chunkFrames = 512
        let format = PCMFormat(sampleRate: sampleRate, channels: 2)
        var offset = 0
        while offset < totalSamples {
            let frames = min(chunkFrames, totalSamples - offset)
            let chunkHostNs = baseHostNs + UInt64(llround(Double(offset) * 1_000_000_000.0 / sampleRate))
            stereo.withUnsafeBufferPointer { ptr in
                detector.ingestOnAudioThread(
                    samples: ptr.baseAddress!.advanced(by: offset * 2),
                    frames: frames,
                    format: format,
                    callbackHostNs: chunkHostNs
                )
            }
            offset += frames
            if offset % (chunkFrames * 20) == 0 {
                detector.flushForTesting()
            }
        }
        detector.flushForTesting()

        let snap = detector.snapshot()
        XCTAssertEqual(snap.droppedChunks, 0)
        XCTAssertEqual(snap.events.count, 4, "All 4 distinct chirps must be detected")
        for (expected, detected) in zip(expectedOnsets, snap.events) {
            XCTAssertEqual(detected.templateID, expected.templateID)
            let expectedNs = baseHostNs + UInt64(llround(Double(expected.sampleOffset) * 1_000_000_000.0 / sampleRate))
            let errMs = abs(Double(Int64(detected.onsetHostNs) - Int64(expectedNs))) / 1_000_000.0
            XCTAssertLessThan(errMs, 0.5, "Chirp \(expected.templateID) onset error \(errMs) ms exceeds 0.5 ms")
            XCTAssertGreaterThan(detected.correlation, 0.90)
        }
    }

    func testDebugChirpDetectorDrainsBeforeFinalSnapshotAndCountsEveryDroppedChunk() {
        let sampleRate = 48_000.0
        let probe = DebugOutputAudioProbe()
        let analyzer = OutputSampleAnalyzer(clock: FakeReceiverClock(startMs: 1_000), debugObserver: probe)
        analyzer.setOnDevice(true, sampleRate: sampleRate)
        probe.chirpDetector.startMonitoring()

        // Generate 1.2 s containing template 0 at sample offset 4800 and ingest without polling/flushing,
        // then immediately call stopMonitoringAndSnapshot() — drain MUST run before snapshot.
        let tmpl = MacDebugChirpTemplates.normalizedFloatTemplates(sampleRate: sampleRate)[0]
        let totalSamples = 57_600
        var stereo = [Int16](repeating: 0, count: totalSamples * 2)
        for i in 0..<tmpl.count {
            let s = Int16(clamping: Int(llround(Double(tmpl[i]) * 200_000.0)))
            stereo[(4_800 + i) * 2] = s
            stereo[(4_800 + i) * 2 + 1] = s
        }
        let fmt = PCMFormat(sampleRate: sampleRate, channels: 2)
        var offset = 0
        while offset < totalSamples {
            let frames = min(512, totalSamples - offset)
            stereo.withUnsafeBufferPointer { ptr in
                analyzer.recordOnAudioThread(samples: ptr.baseAddress!.advanced(by: offset * 2), frames: frames, format: fmt, routeGeneration: 1)
            }
            offset += frames
        }

        let finalSnap = probe.chirpDetector.stopMonitoringAndSnapshot()
        XCTAssertEqual(finalSnap.droppedChunks, 0)
        XCTAssertEqual(finalSnap.events.count, 1, "Queued chirp must be drained before final snapshot")
        XCTAssertEqual(finalSnap.events.first?.templateID, 0)

        // Test ring overflow accounting without background polling: 600 chunks > 512 ring capacity -> 88 dropped.
        let overflowDetector = DebugChirpDetector()
        overflowDetector.enableForTesting()
        let silent = [Int16](repeating: 0, count: 128 * 2)
        for i in 0..<600 {
            silent.withUnsafeBufferPointer { ptr in
                overflowDetector.ingestOnAudioThread(
                    samples: ptr.baseAddress!,
                    frames: 128,
                    format: fmt,
                    callbackHostNs: UInt64(1_000_000 + i * 10_000)
                )
            }
        }
        XCTAssertEqual(overflowDetector.snapshot().droppedChunks, 88, "Every dropped chunk must be counted")
    }
    #endif

    func testAnalyzedLoopbackOutputStreamTransitionsMaintainBoundedStackDepth() {
        final class FakeInnerOutput: LoopbackOutput, @unchecked Sendable {
            var levelDBFS: Float { -120 }
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            func replacePull(_ pull: PlayoutPull?) {}
            func setRunning(_ running: Bool, token: UInt64) {}
        }

        let inner = FakeInnerOutput()
        let analyzer = OutputSampleAnalyzer(clock: FakeReceiverClock(startMs: 1_000))
        let analyzed = AnalyzedLoopbackOutput(inner: inner, analyzer: analyzer)

        final class StackTracker: @unchecked Sendable {
            var minAddr: UInt = .max
            var maxAddr: UInt = 0
            var count: Int = 0
        }
        let tracker = StackTracker()
        analyzed.onStreamEvent = { _ in
            var localMarker: UInt64 = 0
            withUnsafePointer(to: &localMarker) { ptr in
                let addr = UInt(bitPattern: ptr)
                if addr < tracker.minAddr { tracker.minAddr = addr }
                if addr > tracker.maxAddr { tracker.maxAddr = addr }
                tracker.count += 1
            }
        }

        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let devTiming = StreamTiming(fmt, buffer: 512.0 / 48_000.0, latency: 0.005)
        let drainTiming = StreamTiming(fmt, buffer: 480.0 / 48_000.0, latency: 0.0)

        for _ in 0..<5_000 {
            inner.onStreamEvent?(.willStart(devTiming, onDevice: true))
            inner.onStreamEvent?(.willStop)
            inner.onStreamEvent?(.willStart(drainTiming, onDevice: false))
            inner.onStreamEvent?(.willStop)
        }

        XCTAssertEqual(tracker.count, 20_000)
        XCTAssertLessThan(
            tracker.maxAddr - tracker.minAddr,
            4_096,
            "Stack depth spread across 20,000 stream transitions must stay bounded"
        )
    }

    @MainActor
    func testMacTerminationCoordinatorNormalUnblockedCompletesPromptly() {
        let exp = expectation(description: "normal shutdown completes")
        var finishCount = 0
        // Normal unblocked shutdown spawns a thread + Task + MainActor hop; widen deadline on slow
        // shared CI runners (SKYMIC_SLOW_MACHINE=1) while keeping strict 500 ms locally.
        let deadlineMs: UInt64 = Self.isSlowMachine ? 5_000 : 500
        let coord = MacTerminationCoordinator(
            deadlineMs: deadlineMs,
            hooks: .init(
                shutdownRunner: { ReceiverShutdownTokens(listenerToken: 11, outputStopToken: 42) },
                stopOutput: { _ in },
                detachOutputPull: {},
                stopListener: { _ in },
                stopExecutor: {}
            )
        )
        let immediate = coord.beginShutdown(onMainBeforeBackground: {}, onFinished: {
            finishCount += 1
            exp.fulfill()
        })
        XCTAssertFalse(immediate, "Must return .terminateLater promptly")
        wait(for: [exp], timeout: 15.0)
        XCTAssertFalse(coord.didTimeOut)
        XCTAssertTrue(coord.beginShutdown(onMainBeforeBackground: {}, onFinished: { finishCount += 1 }), "Subsequent call after finish returns .terminateNow")
        XCTAssertEqual(finishCount, 1)
    }

    @MainActor
    func testMacTerminationCoordinatorBlockedRunnerEnforcesNonJoiningDeadline() {
        let exp = expectation(description: "blocked runner terminates at deadline")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        var finishCount = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        let coord = MacTerminationCoordinator(
            deadlineMs: 120,
            hooks: .init(
                shutdownRunner: {
                    _ = unblock.wait(timeout: .now() + .seconds(8))
                    return nil
                },
                stopOutput: { _ in },
                detachOutputPull: {},
                stopListener: { _ in },
                stopExecutor: {}
            )
        )
        let immediate = coord.beginShutdown(onMainBeforeBackground: {}, onFinished: {
            finishCount += 1
            exp.fulfill()
        })
        let callMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertFalse(immediate)
        // Non-joining return & deadline bounds: strict locally, widened on SKYMIC_SLOW_MACHINE=1
        // (still strictly below the 8 s semaphore block, and `unblock` stays held until defer).
        let maxCallMs = Self.isSlowMachine ? 2_000.0 : 200.0
        let maxElapsedMs = Self.isSlowMachine ? 6_000.0 : 2_000.0
        XCTAssertLessThan(callMs, maxCallMs, "MainActor must return .terminateLater without waiting for blocked runner")
        wait(for: [exp], timeout: 15.0)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertTrue(coord.didTimeOut)
        XCTAssertLessThan(elapsedMs, maxElapsedMs, "Blocked runner must terminate at deadline without joining 8s block")
        XCTAssertEqual(finishCount, 1)
    }

    @MainActor
    func testMacTerminationCoordinatorBlockedOutputEnforcesNonJoiningDeadline() {
        let exp = expectation(description: "blocked output terminates at deadline")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        var finishCount = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        let coord = MacTerminationCoordinator(
            deadlineMs: 120,
            hooks: .init(
                shutdownRunner: { ReceiverShutdownTokens(listenerToken: 3, outputStopToken: 7) },
                stopOutput: { _ in _ = unblock.wait(timeout: .now() + .seconds(8)) },
                detachOutputPull: {},
                stopListener: { _ in },
                stopExecutor: {}
            )
        )
        XCTAssertFalse(coord.beginShutdown(onMainBeforeBackground: {}, onFinished: {
            finishCount += 1
            exp.fulfill()
        }))
        wait(for: [exp], timeout: 15.0)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertTrue(coord.didTimeOut)
        // Deadline bound: strict 2 s locally, widened to 6 s on SKYMIC_SLOW_MACHINE=1 (still < 8 s block).
        let maxElapsedMs = Self.isSlowMachine ? 6_000.0 : 2_000.0
        XCTAssertLessThan(elapsedMs, maxElapsedMs, "Blocked output stop must terminate at deadline without joining 8s block")
        XCTAssertEqual(finishCount, 1)
    }

    @MainActor
    func testMacTerminationCoordinatorSuspendedListenerEnforcesNonJoiningDeadline() {
        let exp = expectation(description: "suspended listener terminates at deadline")
        let contLock = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        defer {
            contLock.withLock { c -> CheckedContinuation<Void, Never>? in let v = c; c = nil; return v }?.resume()
        }
        var finishCount = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        let coord = MacTerminationCoordinator(
            deadlineMs: 120,
            hooks: .init(
                shutdownRunner: { ReceiverShutdownTokens(listenerToken: 5, outputStopToken: 9) },
                stopOutput: { _ in },
                detachOutputPull: {},
                stopListener: { _ in
                    await withCheckedContinuation { cont in
                        contLock.withLock { $0 = cont }
                    }
                },
                stopExecutor: {}
            )
        )
        XCTAssertFalse(coord.beginShutdown(onMainBeforeBackground: {}, onFinished: {
            finishCount += 1
            exp.fulfill()
        }))
        wait(for: [exp], timeout: 15.0)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertTrue(coord.didTimeOut)
        // Deadline bound: strict 2 s locally, widened to 6 s on SKYMIC_SLOW_MACHINE=1 (continuation stays suspended until defer).
        let maxElapsedMs = Self.isSlowMachine ? 6_000.0 : 2_000.0
        XCTAssertLessThan(elapsedMs, maxElapsedMs, "Permanently suspended listener must not block deadline")
        XCTAssertEqual(finishCount, 1)
    }

    #if DEBUG
    @MainActor
    func testMaskedPairingSheetScreenshotModelRedactsLiveCodeIndependently() {
        let live = PairingSheetModel(
            status: .active(endpoint: "100.64.10.1:47611", code: "2345-6789-ABCD", remainingSeconds: 420),
            replacingDeviceName: "Old iPad",
            copiedToClipboard: false
        )
        let masked = MacAppComposer.maskedPairingSheet(from: live)
        XCTAssertEqual(
            masked.status,
            .active(endpoint: "100.64.10.1:47611", code: "••••-••••-••••", remainingSeconds: 420)
        )
        XCTAssertFalse(masked.pasteText?.contains("2345") ?? true)
        XCTAssertEqual(live.pasteText, "100.64.10.1:47611 2345-6789-ABCD", "Live model must remain unmutated")
    }
    #endif

    func testRTTFreshnessTrackerMarksUnchangedWebRTCValueAsOldAndClearsWhenResponseCountAdvances() {
        let linkID = UUID()
        let pairKey = "100.64.10.1:50000->100.64.10.2:51000"

        var tracker = RTTFreshnessTracker()
        let f1 = tracker.observe(linkID: linkID, rttSource: .selectedCandidatePair, pairKey: pairKey, responsesReceived: 3, nowMs: 1_000)
        XCTAssertFalse(f1.isOld)
        XCTAssertEqual(f1.responseAgeMs, 0)
        XCTAssertEqual(AudioLinkTelemetry(roundTripMs: 108.0, roundTripStale: f1.isOld).formattedRoundTrip, "108 ms")

        let f2 = tracker.observe(linkID: linkID, rttSource: .selectedCandidatePair, pairKey: pairKey, responsesReceived: 3, nowMs: 11_000)
        XCTAssertTrue(f2.isOld)
        XCTAssertEqual(f2.responseAgeMs, 10_000)
        XCTAssertEqual(AudioLinkTelemetry(roundTripMs: 108.0, roundTripStale: f2.isOld).formattedRoundTrip, "108 ms (old)")

        let f3 = tracker.observe(linkID: linkID, rttSource: .selectedCandidatePair, pairKey: pairKey, responsesReceived: 4, nowMs: 11_500)
        XCTAssertFalse(f3.isOld)
        XCTAssertEqual(f3.responseAgeMs, 0)
        XCTAssertEqual(AudioLinkTelemetry(roundTripMs: 1.5, roundTripStale: f3.isOld).formattedRoundTrip, "1.5 ms")
    }

    func testAnswerDeadlineDueAtCommitStartCapturesInternalErrorAndSuppressesAsyncReject() async throws {
        // When the `.answer` alarm deadline is due EXACTLY when the
        // synchronous commit closure begins, the runner reserves the ticket before draining alarms,
        // captures the machine's real `.internalError` refusal for the synchronous commit decision,
        // and issues ZERO asynchronous `signaling.reject` calls.
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let prepareEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releasePrepare = OSAllocatedUnfairLock<CheckedContinuation<Result<Data, SignalFailure>, Never>?>(initialState: nil)
        let answerSDP = sampleSDP
        rtcFactory.onCreate = { link in
            link.answerHandler = { _ in
                await withCheckedContinuation { (cont: CheckedContinuation<Result<Data, SignalFailure>, Never>) in
                    releasePrepare.withLock { $0 = cont }
                    prepareEntered.withLock { $0 = true }
                }
            }
        }

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        let linkID = UUID()
        let ticket = UUID()
        runner.sendSync(.offer(id: linkID, ticket: ticket, peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP))

        let entered = await waitUntil { prepareEntered.withLock { $0 } }
        XCTAssertTrue(entered)

        // Advance the clock to the exact `.answer` alarm deadline WITHOUT waking the runner yet,
        // so the alarm is due at the exact moment `commitAnswerSynchronously` begins!
        let answerAlarm = try XCTUnwrap(alarms.activeAlarms.first { $0.alarm.kind == .answer && $0.alarm.link == linkID })
        clock.set(answerAlarm.alarm.dueMs)

        // Complete answer preparation so `commitAnswer` enters `commitAnswerSynchronously`.
        releasePrepare.withLock { c -> CheckedContinuation<Result<Data, SignalFailure>, Never>? in let v = c; c = nil; return v }?.resume(returning: .success(answerSDP))

        let committed = await waitUntil { signaling.committedAnswers.count == 1 }
        XCTAssertTrue(committed)
        try? await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(signaling.rejectedReplies.count, 0, "Reserved commit ticket must never trigger a second asynchronous signaling.reject")
        XCTAssertEqual(signaling.committedAnswers.count, 1, "Exactly one terminal reply decision must be returned")
        let (_, committedTicket, decision) = signaling.committedAnswers[0]
        XCTAssertEqual(committedTicket, ticket)
        XCTAssertEqual(
            decision,
            .refuse(reply: .internalError, failure: .internalError),
            "Synchronous commit must return ReceiverMachine's actual .internalError refusal from the due .answer alarm"
        )
        XCTAssertEqual(runner.testingPendingTicketCount, 0)
        XCTAssertEqual(runner.testingActiveLinkEntryCount, 0)
    }

    func testShutdownListenerTokenDefeatsInFlightEarlierListenReconcile() async throws {
        // Passing the shutdown machine's `listenerToken` explicitly to
        // `SignalingListener.stop(token:)` defeats an already-in-flight earlier `.listen(token: earlier, port: P)`
        // that races past command-stream cancellation.
        final class FakeTransportListener: SignalingTransportListener, @unchecked Sendable {
            func start(
                onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
                onRuntimeFailure: @escaping @Sendable (String) -> Void
            ) async -> Result<Void, SignalingBindError> { .success(()) }
            func stop() async {}
        }

        final class FakeListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var startCount = 0
            func makeListener(localAddress: String, interfaceName: String, interfaceIndex: UInt32, port: UInt16) throws -> any SignalingTransportListener {
                lock.withLock { startCount += 1 }
                return FakeTransportListener()
            }
            var count: Int { lock.withLock { startCount } }
        }

        struct FixedIdentityProvider: TailscaleIdentityProvider {
            let identity: TailscaleIdentity
            func currentIdentity() async throws -> TailscaleIdentity { identity }
        }

        struct FixedInterfaceProvider: LocalInterfaceProvider {
            let iface: LocalInterfaceAddress
            func ipv4Interfaces() -> [LocalInterfaceAddress] { [iface] }
        }

        let localID = DeviceID(bytes: Array(UInt8(0x31)...UInt8(0x40)))!
        let revision = UUID()
        let store = InMemoryPairingStore()
        try store.replaceLocal(PeerRecord(id: peerID, revision: revision, name: "iPad", key: Data(repeating: 0x33, count: 32), endpoint: nil)!)

        let clock = FakeReceiverClock(startMs: 1_000)
        let sigClock = ContinuousSignalingClock()
        let identity = TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.10.2"])!
        let listenerFactory = FakeListenerFactory()
        let executor = CoreCredentialExecutor(localID: localID, localName: "Mac", store: store, clock: sigClock, callbacks: CoreServerCallbacks())
        let stateChanges = OSAllocatedUnfairLock<[(UInt64, ListenerState)]>(initialState: [])
        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            executor: executor,
            identityProvider: FixedIdentityProvider(identity: identity),
            interfaceProvider: FixedInterfaceProvider(iface: LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.10.1")),
            listenerFactory: listenerFactory,
            clock: sigClock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, _ in stateChanges.withLock { $0.append((token, state)) } },
                onListenerFailed: { _ in },
                onBoundaryInvalidated: nil,
                onOffer: { _, _, _, _, _, _, _ in },
                onTicketCancelled: { _, _ in },
                onReplied: { _, _, _ in }
            )
        )
        defer { Task { await executor.stop() } }

        let runner = ReceiverEffectRunner(
            signaling: ProductionReceiverSignalingDriver(listener: listener, executor: executor),
            rtcFactory: FakeReceiverRTCLinkFactory(),
            router: FakePlayoutRouter(),
            output: FakeReceiverOutput(),
            clock: clock,
            alarmScheduler: FakeReceiverAlarmScheduler()
        )
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        runner.sendSync(.pathChanged)
        let earlierListenToken = runner.currentSnapshot().machine.state.listenerToken

        // Shutdown emits a strictly greater `shutdownListenerToken`.
        let tokens = try XCTUnwrap(runner.shutdown())
        XCTAssertGreaterThan(tokens.listenerToken, earlierListenToken)

        // Explicit `listener.stop(token: tokens.listenerToken)` succeeds and stops the listener.
        await listener.stop(token: tokens.listenerToken)

        // Simulate an already-in-flight earlier `.listen(token: earlierListenToken, port: 47611)`
        // arriving AFTER `listener.stop(token: shutdownListenerToken)`: it MUST be rejected as stale!
        let countAfterStop = listenerFactory.count
        let staleResult = await listener.reconcile(token: earlierListenToken, port: 47_611, activeLinkBoundaries: [:])
        XCTAssertEqual(listenerFactory.count, countAfterStop, "Stale earlier listen token must never restart listener after shutdown")
        if case .listening = staleResult.state {
            XCTFail("Stale earlier listen token must not transition listener back to .listening")
        }
    }

    func testFailedInitialKeychainReadFollowedByValidExistingCredentialOfferAdmitsWithoutRestartOrRepairing() async throws {
        final class FaultInjectableMacStore: PairingStore, @unchecked Sendable {
            private let inner = InMemoryPairingStore()
            private let lock = NSLock()
            private var failLoads = false

            func setFailLoads(_ fail: Bool) { lock.withLock { failLoads = fail } }

            func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
                if lock.withLock({ failLoads }) {
                    throw PairingStoreError.storageFailure("injected Keychain launch read failure")
                }
                return try inner.load()
            }

            func stage(_ record: PeerRecord, expires: Date) throws { try inner.stage(record, expires: expires) }
            func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord { try inner.promote(pendingRevision: pendingRevision, now: now) }
            func replaceLocal(_ record: PeerRecord) throws { try inner.replaceLocal(record) }
            @discardableResult
            func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult { try inner.remove(revision: revision, clearPending: clearPending) }
        }

        final class FakeSessionConn: SignalingConnection, @unchecked Sendable {
            let connectionID = UUID()
            let remoteIPv4Hint: String?
            let boundary: LinkBoundary

            private let lock = NSLock()
            private var closed = false
            private var inbound: [WireFrame] = []
            private var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
            private var written: [WireFrame] = []

            init(boundary: LinkBoundary) {
                self.boundary = boundary
                self.remoteIPv4Hint = boundary.remoteAddress
            }

            var isClosedSnapshot: Bool { lock.withLock { closed } }
            var recordedWrites: [WireFrame] { lock.withLock { written } }

            func pushInbound(_ frame: WireFrame) {
                let w: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    guard !closed else { return nil }
                    if let waiter = readWaiter {
                        readWaiter = nil
                        return waiter
                    }
                    inbound.append(frame)
                    return nil
                }
                w?.resume(returning: .success(frame))
            }

            func startAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> Result<LinkBoundary, SignalFailure> {
                lock.withLock { closed } ? .failure(.cancelled) : .success(boundary)
            }
            func connectAndResolveBoundary(timeoutMs: UInt64, interfaceProvider: any LocalInterfaceProvider) async -> SignalingConnectResult {
                .connected(boundary)
            }
            func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
                let immediate: Result<WireFrame, SignalFailure>? = lock.withLock {
                    if closed { return .failure(.cancelled) }
                    if !inbound.isEmpty { return .success(inbound.removeFirst()) }
                    return nil
                }
                if let immediate { return immediate }
                return await withCheckedContinuation { cont in
                    let alreadyClosed: Bool = lock.withLock {
                        if closed { return true }
                        if !inbound.isEmpty {
                            cont.resume(returning: .success(inbound.removeFirst()))
                            return false
                        }
                        readWaiter = cont
                        return false
                    }
                    if alreadyClosed { cont.resume(returning: .failure(.cancelled)) }
                }
            }
            func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
                lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    written.append(frame)
                    return .success(())
                }
            }
            func enqueueWriteFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64, completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void) {
                let res: Result<Void, SignalFailure> = lock.withLock {
                    guard !closed else { return .failure(.cancelled) }
                    written.append(frame)
                    return .success(())
                }
                completion(res)
            }
            func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
                lock.withLock { closed ? .cancelled : nil }
            }
            func checkLiveBeforeTicketTransfer() -> SignalFailure? { lock.withLock { closed ? .cancelled : nil } }
            func stopDisconnectWatch() {}
            func close() {
                let w: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>? = lock.withLock {
                    closed = true
                    let waiter = readWaiter
                    readWaiter = nil
                    return waiter
                }
                w?.resume(returning: .failure(.cancelled))
            }
            func closeAndWaitForDescriptorClosed() async { close() }
        }

        final class FakeTransportListener: SignalingTransportListener, @unchecked Sendable {
            private let lock = NSLock()
            var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
            func start(
                onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
                onRuntimeFailure: @escaping @Sendable (String) -> Void
            ) async -> Result<Void, SignalingBindError> {
                lock.withLock { self.onNewConnection = onNewConnection }
                return .success(())
            }
            func stop() async { lock.withLock { onNewConnection = nil } }
            func inject(_ conn: any SignalingConnection) {
                let cb = lock.withLock { onNewConnection }
                cb?(conn)
            }
        }

        final class FakeListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var created: [FakeTransportListener] = []
            func makeListener(localAddress: String, interfaceName: String, interfaceIndex: UInt32, port: UInt16) throws -> any SignalingTransportListener {
                let l = FakeTransportListener()
                lock.withLock { created.append(l) }
                return l
            }
            var latest: FakeTransportListener? { lock.withLock { created.last } }
        }

        struct FixedIdentityProvider: TailscaleIdentityProvider {
            let identity: TailscaleIdentity
            func currentIdentity() async throws -> TailscaleIdentity { identity }
        }
        struct FixedInterfaceProvider: LocalInterfaceProvider {
            let iface: LocalInterfaceAddress
            func ipv4Interfaces() -> [LocalInterfaceAddress] { [iface] }
        }

        let localID = DeviceID(bytes: Array(UInt8(0x41)...UInt8(0x50)))!
        let peerRevision = UUID()
        let sharedKey = Data(repeating: 0x7E, count: 32)
        let store = FaultInjectableMacStore()
        try store.replaceLocal(PeerRecord(id: peerID, revision: peerRevision, name: "iPad Pro", key: sharedKey, endpoint: nil)!)

        // Inject transient Keychain read failure at launch BEFORE executor init & bootstrap!
        store.setFailLoads(true)

        let clock = FakeReceiverClock(startMs: 1_000)
        let sigClock = ContinuousSignalingClock()
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()
        let listenerFactory = FakeListenerFactory()
        let identity = TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.10.2"])!

        final class RunnerBridge: @unchecked Sendable {
            weak var runner: ReceiverEffectRunner?
        }
        let bridge = RunnerBridge()

        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: store,
            clock: sigClock,
            pendingExpiryRetryDelayMs: 60_000, // Long timer so immediate Offer arrival tests synchronous publish before admitting Offers!
            callbacks: CoreServerCallbacks(
                onCredentialChanged: { activeRevision, _ in
                    bridge.runner?.sendSync(.credential(active: activeRevision))
                },
                onStorageFailed: { msg in
                    bridge.runner?.send(.storeFailed(msg))
                }
            )
        )

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            executor: executor,
            identityProvider: FixedIdentityProvider(identity: identity),
            interfaceProvider: FixedInterfaceProvider(iface: LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.10.1")),
            listenerFactory: listenerFactory,
            clock: sigClock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, invalidLinks in
                    bridge.runner?.send(.listener(token: token, state, invalidLinks: invalidLinks))
                },
                onListenerFailed: { token in
                    bridge.runner?.send(.listenerFailed(token))
                },
                onBoundaryInvalidated: nil,
                onOffer: { linkID, ticket, peer, rev, session, boundary, sdp in
                    bridge.runner?.send(.offer(id: linkID, ticket: ticket, peer: peer, revision: rev, session: session, boundary: boundary, sdp: sdp))
                },
                onTicketCancelled: { linkID, ticket in
                    bridge.runner?.send(.cancelled(id: linkID, ticket: ticket))
                },
                onReplied: { linkID, ticket, result in
                    bridge.runner?.send(.replied(id: linkID, ticket: ticket, result))
                }
            )
        )

        let runner = ReceiverEffectRunner(
            signaling: ProductionReceiverSignalingDriver(listener: listener, executor: executor),
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: FakeReceiverAlarmScheduler()
        )
        bridge.runner = runner
        defer {
            runner.shutdown()
            Task {
                await listener.stop()
                await executor.stop()
            }
        }

        // Launch bootstrap fails Keychain read via syncAuthoritativeCredential, then listener boots.
        do {
            _ = try await executor.syncAuthoritativeCredential()
            XCTFail("Expected initial Keychain read failure")
        } catch {
            // Expected transient failure at launch.
        }
        let hasPendingBootstrap = await executor.hasPendingAuthoritativeBootstrapSync
        XCTAssertTrue(hasPendingBootstrap, "Failed bootstrap must be distinguished from an empty store")
        runner.send(.boot(47_611))
        let listening = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }
        XCTAssertTrue(listening)
        XCTAssertNil(runner.currentSnapshot().machine.state.revision)

        // Keychain recovers! Now an authenticated Offer arrives using the EXISTING active credential
        // (no pending promotion, no restart, no re-pairing).
        store.setFailLoads(false)
        let connBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.2", index: 11)
        let conn = FakeSessionConn(boundary: connBoundary)
        let clientStore = InMemoryPairingStore()
        let macRecord = PeerRecord(id: localID, revision: peerRevision, name: "Mac", key: sharedKey, endpoint: "100.64.10.1:47611")!
        try clientStore.replaceLocal(macRecord)
        let clientCodec = CoreClientSessionCodec(localID: peerID, pinnedPeer: macRecord, store: clientStore, clock: sigClock)
        let helloFrame = try await clientCodec.encodeHello().get().frame

        let activeListener = try XCTUnwrap(listenerFactory.latest)
        activeListener.inject(conn)
        conn.pushInbound(helloFrame)

        let gotChallenge = await waitUntil { conn.recordedWrites.contains { $0.rawType == FrameType.challenge.rawValue } }
        XCTAssertTrue(gotChallenge)
        let challengeFrame = try XCTUnwrap(conn.recordedWrites.first { $0.rawType == FrameType.challenge.rawValue })
        _ = try await clientCodec.verifyChallenge(challengeFrame, waitToken: 1).get()

        let offerFrame = try await clientCodec.encodeOffer(session: UUID(), sdp: sampleSDP).get().frame
        conn.pushInbound(offerFrame)

        // Receiver MUST synchronously publish the authoritative active revision BEFORE admitting the Offer,
        // so ReceiverMachine accepts the Offer and commits a signed Answer (NOT RejectPlain.notRecognised)!
        let gotReply = await waitUntil(timeoutSeconds: 15.0) {
            conn.recordedWrites.contains {
                $0.rawType == FrameType.answer.rawValue || $0.rawType == FrameType.rejectPlain.rawValue
            }
        }
        XCTAssertTrue(gotReply, "Expected signed Answer reply to existing-credential Offer after Keychain recovery")
        let replyFrame = try XCTUnwrap(conn.recordedWrites.first {
            $0.rawType == FrameType.answer.rawValue || $0.rawType == FrameType.rejectPlain.rawValue
        })
        XCTAssertEqual(
            replyFrame.rawType,
            FrameType.answer.rawValue,
            "Existing active credential Offer after transient launch Keychain failure must receive signed Answer, not RejectPlain(notRecognised)"
        )
        XCTAssertEqual(runner.currentSnapshot().machine.state.revision, peerRevision)
        let clearedBootstrap = await executor.hasPendingAuthoritativeBootstrapSync
        XCTAssertFalse(clearedBootstrap)
    }

    func testExecutorSerializedBootstrapRetryRecoversRevisionWithoutOfferAndDistinguishesEmptyStore() async throws {
        final class ToggleFailStore: PairingStore, @unchecked Sendable {
            private let inner = InMemoryPairingStore()
            private let lock = NSLock()
            private var failLoads = false
            func setFailLoads(_ fail: Bool) { lock.withLock { failLoads = fail } }
            func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
                if lock.withLock({ failLoads }) { throw PairingStoreError.storageFailure("transient") }
                return try inner.load()
            }
            func stage(_ record: PeerRecord, expires: Date) throws { try inner.stage(record, expires: expires) }
            func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord { try inner.promote(pendingRevision: pendingRevision, now: now) }
            func replaceLocal(_ record: PeerRecord) throws { try inner.replaceLocal(record) }
            @discardableResult
            func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult { try inner.remove(revision: revision, clearPending: clearPending) }
        }

        let localID = DeviceID(bytes: Array(UInt8(0x45)...UInt8(0x54)))!
        let peerRevision = UUID()
        let store = ToggleFailStore()
        try store.replaceLocal(PeerRecord(id: peerID, revision: peerRevision, name: "iPad", key: Data(repeating: 0x55, count: 32), endpoint: nil)!)
        store.setFailLoads(true)

        let published = OSAllocatedUnfairLock<[UUID?]>(initialState: [])
        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: store,
            clock: ContinuousSignalingClock(),
            pendingExpiryRetryDelayMs: 40,
            callbacks: CoreServerCallbacks(
                onCredentialChanged: { rev, _ in published.withLock { $0.append(rev) } }
            )
        )
        defer { Task { await executor.stop() } }

        do {
            _ = try await executor.syncAuthoritativeCredential()
            XCTFail("Expected bootstrap failure")
        } catch {}
        let pendingBefore = await executor.hasPendingAuthoritativeBootstrapSync
        XCTAssertTrue(pendingBefore)
        XCTAssertTrue(published.withLock { $0.isEmpty }, "Failed bootstrap must not publish nil")

        // Recover Keychain: serialized retry task must publish peerRevision automatically without any incoming Offer!
        store.setFailLoads(false)
        let autoPublished = await waitUntil(timeoutSeconds: 15.0) {
            published.withLock { $0.last == .some(peerRevision) }
        }
        XCTAssertTrue(autoPublished, "Serialized executor retry must publish active revision once Keychain recovers")
        let pendingAfter = await executor.hasPendingAuthoritativeBootstrapSync
        XCTAssertFalse(pendingAfter)

        // Contrast: empty store succeeds cleanly and publishes nil with pending == false.
        let emptyStore = InMemoryPairingStore()
        let emptyPublished = OSAllocatedUnfairLock<[UUID?]>(initialState: [])
        let emptyExec = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: emptyStore,
            clock: ContinuousSignalingClock(),
            callbacks: CoreServerCallbacks(
                onCredentialChanged: { rev, _ in emptyPublished.withLock { $0.append(rev) } }
            )
        )
        defer { Task { await emptyExec.stop() } }
        let (_, summary) = try await emptyExec.syncAuthoritativeCredential()
        XCTAssertNil(summary.activeRevision)
        let emptyPending = await emptyExec.hasPendingAuthoritativeBootstrapSync
        XCTAssertFalse(emptyPending)
        XCTAssertEqual(emptyPublished.withLock { $0.count }, 1)
        XCTAssertNil(emptyPublished.withLock { $0[0] })
    }

    @MainActor
    func testDelayedStagingPromotionAndForgotDoNotClobberRegeneratedCodeB() async throws {
        final class FakeTransportListener: SignalingTransportListener, @unchecked Sendable {
            func start(
                onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
                onRuntimeFailure: @escaping @Sendable (String) -> Void
            ) async -> Result<Void, SignalingBindError> { .success(()) }
            func stop() async {}
        }
        final class FakeListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
            func makeListener(localAddress: String, interfaceName: String, interfaceIndex: UInt32, port: UInt16) throws -> any SignalingTransportListener {
                FakeTransportListener()
            }
        }
        struct FixedIdentityProvider: TailscaleIdentityProvider {
            let identity: TailscaleIdentity
            func currentIdentity() async throws -> TailscaleIdentity { identity }
        }
        struct FixedInterfaceProvider: LocalInterfaceProvider {
            let iface: LocalInterfaceAddress
            func ipv4Interfaces() -> [LocalInterfaceAddress] { [iface] }
        }

        let localID = DeviceID(bytes: Array(UInt8(0x51)...UInt8(0x60)))!
        let store = InMemoryPairingStore()
        let oldRev = UUID()
        try store.replaceLocal(PeerRecord(id: peerID, revision: oldRev, name: "Old iPad", key: Data(repeating: 0x11, count: 32), endpoint: nil)!)

        let sigClock = ContinuousSignalingClock()
        let uiClock = FakeReceiverClock(startMs: 1_000)

        let delayedCallbacks = OSAllocatedUnfairLock<[@MainActor () -> Void]>(initialState: [])
        final class CoordBox: @unchecked Sendable {
            weak var coord: MacPairingCoordinator?
        }
        let box = CoordBox()

        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: "Mac",
            store: store,
            clock: sigClock,
            callbacks: CoreServerCallbacks(
                onStagedPending: { codeToken, revision, _ in
                    delayedCallbacks.withLock {
                        $0.append {
                            box.coord?.handleStagedPending(
                                codeToken: codeToken,
                                revision: revision,
                                replacingDeviceName: nil
                            )
                        }
                    }
                },
                onPromoted: { revision, _ in
                    delayedCallbacks.withLock {
                        $0.append {
                            box.coord?.handlePromoted(revision: revision)
                        }
                    }
                },
                onForgot: { revision, cancelledCodeToken, invalidatedRevisions in
                    delayedCallbacks.withLock {
                        $0.append {
                            box.coord?.handleForgot(
                                revision: revision,
                                cancelledCodeToken: cancelledCodeToken,
                                invalidatedRevisions: invalidatedRevisions
                            )
                        }
                    }
                }
            )
        )
        let identity = TailscaleIdentity(selfAddress: "100.64.10.1", peerAddresses: ["100.64.10.2"])!
        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            executor: executor,
            identityProvider: FixedIdentityProvider(identity: identity),
            interfaceProvider: FixedInterfaceProvider(iface: LocalInterfaceAddress(name: "utun4", index: 11, address: "100.64.10.1")),
            listenerFactory: FakeListenerFactory(),
            clock: sigClock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { _, _, _ in },
                onListenerFailed: { _ in },
                onBoundaryInvalidated: nil,
                onOffer: { _, _, _, _, _, _, _ in },
                onTicketCancelled: { _, _ in },
                onReplied: { _, _, _ in }
            )
        )
        defer {
            Task {
                await listener.stop()
                await executor.stop()
            }
        }
        _ = await listener.reconcile(token: 1, port: 47_611, activeLinkBoundaries: [:])

        let coord = MacPairingCoordinator(
            codeController: executor,
            clock: uiClock,
            onSheetChanged: { _ in },
            onPairingActiveChanged: { _ in }
        )
        box.coord = coord

        // 1. Open pairing sheet -> issues Code A (token 1).
        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 1)
        let rawCodeA = await executor.activePairingCodeInfo
        let codeAInfo = try XCTUnwrap(rawCodeA)
        XCTAssertEqual(codeAInfo.token, 1)

        // 2. Client stages pending revA using Code A on the executor; callback is held (delayed MainActor delivery).
        let clientStore = InMemoryPairingStore()
        let endpoint = try PairingEndpoint.parse("100.64.10.1:47611", allowDefaultPort: true)
        let clientCodec = CoreClientPairingCodec(
            localID: peerID,
            localName: "iPad A",
            endpoint: endpoint,
            code: codeAInfo.code,
            store: clientStore,
            clock: sigClock
        )
        let pairExID = UUID()
        let pairBoundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.2", index: 11)
        let openedPair = await executor.openExchange(
            exchangeID: pairExID,
            kind: .pairing,
            boundary: pairBoundary,
            closeConnection: {}
        )
        XCTAssertTrue(openedPair.admitted)
        let exToken = try XCTUnwrap(openedPair.token)
        let initFrame = try await clientCodec.encodePairInit().get().frame
        guard case let .sendAndContinue(respFrame, serverWait1) = await executor.pairStep(
            exchangeID: pairExID,
            token: exToken,
            source: "100.64.10.2",
            frame: initFrame,
            waitToken: nil
        ) else {
            return XCTFail("Expected PairResp")
        }
        guard case let .sendAndContinue(confirmIFrame, _) = await clientCodec.handleServerFrame(respFrame, waitToken: 1) else {
            return XCTFail("Expected PairConfirmI")
        }
        guard case let .sendAndContinue(confirmRFrame, _) = await executor.pairStep(
            exchangeID: pairExID,
            token: exToken,
            source: "100.64.10.2",
            frame: confirmIFrame,
            waitToken: serverWait1.token
        ) else {
            return XCTFail("Expected PairConfirmR")
        }
        // Client commits locally on PairConfirmR (PairDone lost before regeneration).
        guard case .commitAndSendPairDone = await clientCodec.handleServerFrame(confirmRFrame, waitToken: 2) else {
            return XCTFail("Expected commitAndSendPairDone")
        }
        XCTAssertEqual(delayedCallbacks.withLock { $0.count }, 1, "Expected 1 held onStagedPending callback for code A")

        // 3. Before code A's delayed onStagedPending reaches MainActor, user generates Code B (token 2)!
        coord.issueNewCode(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 2)
        let rawCodeB = await executor.activePairingCodeInfo
        let codeBInfo = try XCTUnwrap(rawCodeB)
        XCTAssertEqual(codeBInfo.token, 2)

        // 4. Now deliver code A's delayed onStagedPending callback!
        let stagedBatch = delayedCallbacks.withLock { list -> [@MainActor () -> Void] in let copy = list; list.removeAll(); return copy }
        for cb in stagedBatch { cb() }

        XCTAssertEqual(coord.activeCodeToken, 2, "Delayed staging for code A must NOT clear regenerated code B")
        XCTAssertNil(coord.stagedPendingRevision, "Delayed staging for code A must NOT associate A's revision with code B's sheet")
        if case .active(_, let displayedCode, _) = coord.pairingSheet.status {
            XCTAssertEqual(displayedCode, codeBInfo.code.formatted)
        } else {
            XCTFail("Sheet must still display code B, got \(coord.pairingSheet.status)")
        }

        // 5. Simulate A's subsequent promotion (e.g. via authenticated Offer) while B is still valid in executor!
        let summaryAfterStage = try await executor.credentialSummary()
        let pendingRevA = try XCTUnwrap(summaryAfterStage.pendingRevision)
        coord.handlePromoted(revision: pendingRevA)

        XCTAssertTrue(coord.isSheetVisible, "Delayed promotion of A must NOT dismiss code B's sheet")
        XCTAssertEqual(coord.activeCodeToken, 2, "Code B token must remain active on sheet")
        let stillActiveInExec = await executor.activePairingCodeInfo
        XCTAssertEqual(stillActiveInExec?.token, 2)

        // 6. Delayed onForgot from removing oldRev BEFORE issuing Code C must NOT wipe newly issued Code C!
        coord.closePairing()
        await coord.drainPendingOperations()
        _ = try await executor.revokeDevice(revision: oldRev)
        let forgotBatch = delayedCallbacks.withLock { list -> [@MainActor () -> Void] in let copy = list; list.removeAll(); return copy }
        XCTAssertEqual(forgotBatch.count, 1)

        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        let codeCToken = try XCTUnwrap(coord.activeCodeToken)

        for cb in forgotBatch { cb() }
        XCTAssertTrue(coord.isSheetVisible, "Delayed onForgot from before Code C was issued must NOT wipe Code C's sheet")
        XCTAssertEqual(coord.activeCodeToken, codeCToken, "Delayed onForgot must NOT clear a fresher code issued after revokeDevice")
    }

    @MainActor
    func testMatchingPromotionShowsSuccessStateThenAutoDismissesWindow() async throws {
        final class FakeCodeController: MacPairingCodeControlling, @unchecked Sendable {
            private let lock = NSLock()
            private var nextToken: UInt64 = 1
            func issuePairingCode() async throws -> IssuedPairingCode {
                let tok = lock.withLock { () -> UInt64 in let v = nextToken; nextToken += 1; return v }
                let code = try PairingCode.parse("2345-6789-ABCD")
                return IssuedPairingCode(token: tok, code: code, expiresAtMs: 600_000)
            }
            func cancelPairingCode() async {}
        }

        let clock = FakeReceiverClock(startMs: 1_000)
        var dismissCount = 0
        let coord = MacPairingCoordinator(
            codeController: FakeCodeController(),
            clock: clock,
            onSheetChanged: { _ in },
            onPairingActiveChanged: { _ in },
            onDismissWindowRequested: { dismissCount += 1 },
            successAutoDismissDelayMs: 60
        )

        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        XCTAssertEqual(coord.activeCodeToken, 1)

        let stagedRev = UUID()
        coord.handleStagedPending(codeToken: 1, revision: stagedRev, replacingDeviceName: nil)
        XCTAssertEqual(coord.pairingSheet.status, .pendingConfirmation)

        coord.handlePromoted(revision: stagedRev, deviceName: "iPad Pro")

        // 1. Immediately after promotion, owner sees a clear `.succeeded` state — NEVER `.unavailable`!
        XCTAssertEqual(coord.pairingSheet.status, .succeeded(deviceName: "iPad Pro"))
        XCTAssertTrue(coord.isSheetVisible, "Window must remain briefly visible in .succeeded state before auto-dismissing")
        XCTAssertEqual(dismissCount, 0)

        // 2. Window closes by itself after the brief success display!
        let dismissed = await waitUntilMain(timeoutSeconds: 15.0) {
            !coord.isSheetVisible && dismissCount == 1
        }
        XCTAssertTrue(dismissed, "Actual pairing window must auto-dismiss after showing success state")
        XCTAssertEqual(coord.pairingSheet.status, .succeeded(deviceName: "iPad Pro"))

        // Idempotent closePairing from NSWindow.willClose / onDisappear must NOT overwrite .succeeded or double-dismiss.
        coord.closePairing()
        XCTAssertEqual(coord.pairingSheet.status, .succeeded(deviceName: "iPad Pro"))
        XCTAssertEqual(dismissCount, 1)

        // 3. Reopening pairing during the success display cancels the stale auto-dismiss timer!
        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        let stagedRev2 = UUID()
        coord.handleStagedPending(codeToken: 2, revision: stagedRev2, replacingDeviceName: nil)
        coord.handlePromoted(revision: stagedRev2, deviceName: "iPad Mini")
        XCTAssertEqual(coord.pairingSheet.status, .succeeded(deviceName: "iPad Mini"))

        // Reopen immediately before the 60 ms timer fires.
        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: nil)
        await coord.drainPendingOperations()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(coord.isSheetVisible, "Stale auto-dismiss timer must never close a newly reopened pairing window")
        XCTAssertEqual(dismissCount, 1)

        // 4. Reopening pairing AFTER an auto-dismiss has already completed stays active and visible.
        let stagedRev3 = UUID()
        coord.handleStagedPending(codeToken: 3, revision: stagedRev3, replacingDeviceName: nil)
        coord.handlePromoted(revision: stagedRev3, deviceName: "iPad Air")
        let dismissed2 = await waitUntilMain(timeoutSeconds: 15.0) {
            !coord.isSheetVisible && dismissCount == 2
        }
        XCTAssertTrue(dismissed2)
        coord.openPairing(endpoint: "100.64.10.1:47611", replacingDeviceName: "iPad Air")
        await coord.drainPendingOperations()
        XCTAssertTrue(coord.isSheetVisible)
        if case .active = coord.pairingSheet.status {
            // Expected active state after reopen.
        } else {
            XCTFail("Expected .active after reopening pairing post-auto-dismiss, got \(coord.pairingSheet.status)")
        }
    }

    #if DEBUG
    func testQuitBlockHooksEmitAndRecordEntryEvidence() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }

        let debugState = MacDebugState()
        for target in ["output", "listener", "runner"] {
            debugState.recordQuitHookEntered(target, fd: fds[1])
        }
        close(fds[1])
        fds[1] = -1

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 512)
        while true {
            let n = read(fds[0], &buf, buf.count)
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
        }
        let text = try XCTUnwrap(String(data: raw, encoding: .utf8))
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(
            lines,
            [
                "\(MacDebugState.quitHookMarkerPrefix)output",
                "\(MacDebugState.quitHookMarkerPrefix)listener",
                "\(MacDebugState.quitHookMarkerPrefix)runner",
            ]
        )
        XCTAssertEqual(
            debugState.enteredQuitBlockTargets.withLock { $0 },
            ["output", "listener", "runner"]
        )
    }
    #endif

    func testFailedWarmRouteSuppressesSelectedHealthClosesIncumbentAndNotifiesMachine() async throws {
        let revision = UUID()
        let clock = FakeReceiverClock(startMs: 1_000)
        let alarms = FakeReceiverAlarmScheduler()
        let signaling = FakeReceiverSignaling(activeRevision: revision)
        let rtcFactory = FakeReceiverRTCLinkFactory()
        let router = FakePlayoutRouter()
        let output = FakeReceiverOutput()

        let runner = ReceiverEffectRunner(
            signaling: signaling,
            rtcFactory: rtcFactory,
            router: router,
            output: output,
            clock: clock,
            alarmScheduler: alarms
        )
        defer { runner.shutdown() }

        signaling.onReconcile = { [weak runner] token, port, _ in
            if let port {
                runner?.send(.listener(token: token, .listening(address: "100.64.10.1", index: 11, port: port), invalidLinks: []))
            }
        }
        runner.sendSync(.credential(active: revision))
        runner.sendSync(.boot(47_611))
        _ = await waitUntil {
            if case .listening = runner.currentSnapshot().machine.state.listener { return true }
            return false
        }

        // 1. Establish and select incumbent Link A.
        let linkAID = UUID()
        runner.sendSync(.offer(id: linkAID, ticket: UUID(), peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP))
        _ = await waitUntil { runner.currentSnapshot().machine.state.staged?.committed == true }
        let linkA = try XCTUnwrap(rtcFactory.link(for: linkAID))
        linkA.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkA.emit(.channelOpen)
        _ = await waitUntil { !linkA.sentControls.isEmpty }
        linkA.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        linkA.emit(.packets(3))
        let aSelected = await waitUntil { router.routedLinkID == linkAID && runner.currentSnapshot().machine.state.active?.id == linkAID }
        XCTAssertTrue(aSelected)

        // 2. Stage replacement Link B, configure router to FAIL switching to B!
        let linkBID = UUID()
        router.failTargetIDs = [linkBID]
        runner.sendSync(.offer(id: linkBID, ticket: UUID(), peer: peerID, revision: revision, session: UUID(), boundary: boundary, sdp: sampleSDP))
        _ = await waitUntil { runner.currentSnapshot().machine.state.staged?.id == linkBID && runner.currentSnapshot().machine.state.staged?.committed == true }
        let linkB = try XCTUnwrap(rtcFactory.link(for: linkBID))
        linkB.emit(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        linkB.emit(.channelOpen)
        _ = await waitUntil { !linkB.sentControls.isEmpty }
        linkB.emit(.control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0)))
        linkB.emit(.packets(3))

        // 3. Machine must NOT remain selected on failed B; B must NEVER receive `health(..., selected: true)`,
        //    B must be closed with `.unavailable`, and incumbent A must be closed cleanly!
        let settled = await waitUntil {
            runner.currentSnapshot().machine.state.active == nil
                && !linkA.closedReasons.isEmpty
                && linkB.closedReasons.contains(.unavailable)
        }
        XCTAssertTrue(settled, "Failed warm replacement must close both A and B and clear active selection")
        let bReceivedSelectedTrue = linkB.sentControls.contains(where: { ctrl in
            if case .health(_, _, _, selected: true, _) = ctrl { return true }
            return false
        })
        XCTAssertFalse(bReceivedSelectedTrue, "Point 4: failed route target B must NEVER receive health(selected: true)")
        XCTAssertNil(runner.currentSnapshot().machine.state.active, "Point 4: machine must not stay selected and silent")
    }
}
