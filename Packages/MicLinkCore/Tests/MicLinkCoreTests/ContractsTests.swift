// SPDX-License-Identifier: MIT

import Foundation
import XCTest
import MicLinkCore

final class ContractsTests: XCTestCase {
    private static func assertSendable<T: Sendable>(_: T.Type) {}

    func testDeviceIDLengthValidationHashableAndCodable() throws {
        Self.assertSendable(DeviceID.self)

        let bytes16: [UInt8] = [0x0A, 0xBC, 0x01, 0xFF, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
        let id = try XCTUnwrap(DeviceID(bytes: bytes16))
        XCTAssertEqual(id.bytes, bytes16)
        XCTAssertEqual(id, DeviceID(bytes: bytes16))
        XCTAssertEqual(Set([id, id]).count, 1)

        XCTAssertNil(DeviceID(bytes: []))
        XCTAssertNil(DeviceID(bytes: Array(repeating: 1, count: 15)))
        XCTAssertNil(DeviceID(bytes: Array(repeating: 1, count: 17)))
        XCTAssertNil(DeviceID(bytes: Array(repeating: 1, count: 32)))

        let encoded = try JSONEncoder().encode(id)
        let decoded = try JSONDecoder().decode(DeviceID.self, from: encoded)
        XCTAssertEqual(decoded, id)

        // Decoding must enforce the 16-byte invariant.
        for badLength in [0, 1, 15, 17, 32] {
            let badData = try JSONEncoder().encode(Array(repeating: UInt8(7), count: badLength))
            XCTAssertThrowsError(try JSONDecoder().decode(DeviceID.self, from: badData)) { error in
                guard case DecodingError.dataCorrupted = error else {
                    XCTFail("Expected DecodingError.dataCorrupted for length \(badLength), got \(error)")
                    return
                }
            }
        }
    }

    func testPeerRecordValidationAndRedaction() throws {
        Self.assertSendable(PeerRecord.self)

        let id = try XCTUnwrap(DeviceID(bytes: Array(UInt8(0)..<UInt8(16))))
        let revision = UUID()
        let key32 = Data(Array(UInt8(101)...UInt8(132)))

        let record = try XCTUnwrap(
            PeerRecord(id: id, revision: revision, name: "Studio iPad", key: key32, endpoint: "100.64.0.10:47611")
        )
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.revision, revision)
        XCTAssertEqual(record.name, "Studio iPad")
        XCTAssertEqual(record.key, key32)
        XCTAssertEqual(record.endpoint, "100.64.0.10:47611")

        let noEndpoint = PeerRecord(id: id, revision: revision, name: "iPad", key: key32, endpoint: nil)
        XCTAssertNotNil(noEndpoint)
        XCTAssertNil(noEndpoint?.endpoint)

        for badLength in [0, 16, 31, 33, 64] {
            XCTAssertNil(
                PeerRecord(id: id, revision: revision, name: "iPad", key: Data(repeating: 1, count: badLength), endpoint: nil)
            )
        }

        var printed = ""
        print(record, to: &printed)
        var debugPrinted = ""
        debugPrint(record, to: &debugPrinted)

        let outputs = [
            record.description,
            record.debugDescription,
            "\(record)",
            String(describing: record),
            String(reflecting: record),
            printed.trimmingCharacters(in: .newlines),
            debugPrinted.trimmingCharacters(in: .newlines),
        ]
        for output in outputs {
            XCTAssertEqual(output, "PeerRecord(redacted)")
            XCTAssertFalse(output.contains("Studio iPad"))
            XCTAssertFalse(output.contains("100.64.0.10"))
            XCTAssertFalse(output.contains(revision.uuidString))
        }
    }

    func testLinkBoundaryAndSignalEnumsEquatable() {
        let b1 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.2", index: 12)
        let b2 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.2", index: 12)
        let b3 = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.2", index: 13)
        XCTAssertEqual(b1, b2)
        XCTAssertNotEqual(b1, b3)
        XCTAssertEqual(b1.localAddress, "100.64.0.1")
        XCTAssertEqual(b1.remoteAddress, "100.64.0.2")
        XCTAssertEqual(b1.localInterfaceIndex, 12)

        let failures: [SignalFailure] = [
            .plainBusy, .plainVersion, .notRecognised, .badTag, .malformed, .timeout,
            .busy, .noCandidate, .unavailable, .cancelled, .internalError, .boundaryViolation,
        ]
        XCTAssertEqual(failures.count, 12)
        XCTAssertEqual(SignalFailure.badTag, .badTag)
        XCTAssertNotEqual(SignalFailure.badTag, .timeout)

        let state = Control.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0)
        let health = Control.health(seq: 1, ack: 1, rx: 42, selected: true, output: true)
        let muteReq = Control.muteRequest(seq: 2, id: 1, muted: true, muteRev: 0)
        let bye = Control.bye(seq: 2, reason: "stop")
        let ping = Control.ping(seq: 3, ns: 123)
        let pong = Control.pong(seq: 4, ns: 123)
        XCTAssertEqual(state, .state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0))
        XCTAssertEqual(muteReq, .muteRequest(seq: 2, id: 1, muted: true, muteRev: 0))
        XCTAssertNotEqual(state, health)
        XCTAssertNotEqual(muteReq, health)
        XCTAssertNotEqual(bye, ping)
        XCTAssertNotEqual(ping, pong)

        XCTAssertEqual(OutputState.running, .running)
        XCTAssertEqual(OutputState.failed("err"), .failed("err"))
        XCTAssertNotEqual(OutputState.deviceMissing, .stopped)

        XCTAssertEqual(
            ListenerState.listening(address: "100.64.0.2", index: 5, port: 47611),
            .listening(address: "100.64.0.2", index: 5, port: 47611)
        )
        XCTAssertNotEqual(ListenerState.portInUse(47611), .unavailable("down"))

        XCTAssertEqual(Reply.answer(Data([1, 2])), .answer(Data([1, 2])))
        XCTAssertNotEqual(Reply.busy, .noCandidate)
    }

    func testMachineTypesAllCasesAndAudioBoundary() throws {
        let allPermissions: [CapturePermission] = [.undetermined, .pending, .granted, .denied]
        XCTAssertEqual(allPermissions.count, 4)
        XCTAssertEqual(CapturePermission.pending, .pending)
        XCTAssertNotEqual(CapturePermission.granted, .denied)
        Self.assertSendable(CapturePermission.self)

        let allTimers: Set<TimerKind> = [
            .retry, .open, .negotiation, .snapshot, .report, .audio, .verify,
            .answer, .health, .sender, .drop, .outputRetry, .outputStop, .recheck, .muteConfirm,
        ]
        XCTAssertEqual(allTimers.count, 15)

        let allPhases: [Slot.Phase] = [
            .opening, .creating, .preparing, .negotiating, .applying, .answering,
            .verifying, .receiving, .paused, .stalled,
        ]
        XCTAssertEqual(allPhases.count, 10)
        XCTAssertEqual(Slot.Phase.verifying, .verifying)
        XCTAssertNotEqual(Slot.Phase.receiving, .stalled)

        let state = MachineState()
        XCTAssertEqual(state, MachineState())
        XCTAssertEqual(state.epoch, 0)
        XCTAssertEqual(state.nextToken, 1)
        XCTAssertTrue(state.alarms.isEmpty)
        XCTAssertNil(state.active)
        XCTAssertNil(state.staged)
        XCTAssertEqual(state.capture, .off)
        XCTAssertEqual(state.listener, .stopped)
        XCTAssertEqual(state.port, Timing.defaultPort)
        XCTAssertEqual(state.output, .stopped)
        XCTAssertEqual(state.violations, 0)

        let id = try XCTUnwrap(DeviceID(bytes: Array(repeating: 0xAA, count: 16)))
        let linkID = UUID()
        let revision = UUID()
        let session = UUID()
        let ticket = UUID()
        let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.2", index: 7)
        let sdp = Data("v=0\r\n".utf8)

        let linkEvents: [LinkEvent] = [
            .opened(.success(boundary)),
            .created(.success(())),
            .prepared(.success(sdp)),
            .negotiated(.success(sdp)),
            .applied(.failure(.malformed)),
            .answerReady(ticket: ticket, revision: revision, .success(sdp)),
            .transport(iceConnected: true, dtlsConnected: true, selected: boundary),
            .channelOpen,
            .control(.bye(seq: 1, reason: "stop")),
            .packets(10),
            .closed(.timeout),
        ]
        XCTAssertEqual(linkEvents.count, 11)

        let linkEffects: [LinkEffect] = [
            .open(device: id, revision: revision),
            .create(boundary),
            .prepare,
            .negotiate(session: session, offer: sdp),
            .applyAnswer(sdp),
            .answer(ticket: ticket, revision: revision, offer: sdp),
            .gate(true),
            .send(.health(seq: 1, ack: 0, rx: 0, selected: false, output: false)),
            .recheckBoundary,
            .close,
        ]
        XCTAssertEqual(linkEffects.count, 10)
        XCTAssertEqual(linkEffects[0], .open(device: id, revision: revision))
        XCTAssertNotEqual(linkEffects[1], linkEffects[2])

        let events: [Event] = [
            .start(id, revision: revision),
            .stop,
            .mute(true),
            .settings(CaptureSettings(voiceProcessing: .on, bluetoothMic: true)),
            .foreground(true),
            .permission(1, granted: true),
            .pathChanged,
            .capture(1, .running),
            .startFailed(1, CaptureFailure(category: .startFailed)),
            .link(epoch: 1, id: linkID, .channelOpen),
            .boot(47611),
            .sleep,
            .wake,
            .pairing(true),
            .listenerFailed(1),
            .credential(active: revision),
            .storeFailed("io"),
            .offer(id: linkID, ticket: ticket, peer: id, revision: revision, session: session, boundary: boundary, sdp: sdp),
            .cancelled(id: linkID, ticket: ticket),
            .replied(id: linkID, ticket: ticket, .success(())),
            .listener(token: 1, .stopped, invalidLinks: [linkID]),
            .output(token: 1, .running),
            .deviceReturned,
            .blackHolePresent(true),
            .requestMute(true),
            .publishStateSnapshot(epoch: 1, linkID: linkID),
            .shutdown,
        ]
        XCTAssertEqual(events.count, 27)

        let effects: [Effect] = [
            .requestPermission(1),
            .checkPermissionStatus(1),
            .start(1, CaptureSettings(), muted: false),
            .stop(1),
            .retryCapture(1),
            .mute(1, true),
            .remoteMuteRequest(epoch: 1, linkID: linkID, muted: true, observedMuteRev: 0),
            .applySettings(1, CaptureSettings(voiceProcessing: .on, bluetoothMic: false)),
            .link(epoch: 1, id: linkID, .close),
            .reply(id: linkID, ticket: ticket, .busy),
            .route(from: nil, to: linkID),
            .listen(token: 1, port: 47611),
            .cancelPairing,
            .output(token: 1, run: true),
            .notify("hi"),
        ]
        XCTAssertEqual(effects.count, 15)
        XCTAssertEqual(effects[8], .link(epoch: 1, id: linkID, .close))
        XCTAssertNotEqual(effects[8], .cancelPairing)

        let statuses: [SenderConnectionStatus] = [
            .stopped, .waitingForPermission, .waitingForActivation,
            .connecting, .verifying, .recovering, .connected,
        ]
        XCTAssertEqual(statuses.count, 7)
        XCTAssertEqual(SenderConnectionStatus.waitingForPermission.displayText, "Waiting for microphone permission")
        XCTAssertEqual(SenderConnectionStatus.waitingForActivation.displayText, "Open SkyMic to start the microphone")

        Self.assertSendable(CaptureErrorDomain.self)
        Self.assertSendable(CaptureErrorDetail.self)
        Self.assertSendable(CaptureFailureCategory.self)
        Self.assertSendable(CaptureFailure.self)
        Self.assertSendable(CaptureEvent.self)
        Self.assertSendable(SenderTerminalReason.self)
        Self.assertSendable(SenderTerminalReason.Failure.self)
        let hwFailure = CaptureFailure(
            category: .hardwareError,
            detail: CaptureErrorDetail(domain: .osStatus, code: -10863)
        )
        let startFailure = CaptureFailure(
            category: .sessionBusy,
            detail: CaptureErrorDetail(domain: .osStatus, code: 560_030_580)
        )
        let terminalReasons: [SenderTerminalReason] = [
            .userStopped,
            .revokedByMac,
            .repeatedlyRefused,
            .permissionDenied,
            .credentialRemoved,
            .credentialChanged,
            .needsUserStart,
            .failure(.hardwareFailure(hwFailure)),
            .failure(.captureStoppedUnexpectedly),
            .failure(.captureStartFailed(startFailure)),
            .failure(.localBoundaryViolation),
        ]
        XCTAssertEqual(terminalReasons.count, 11)
        XCTAssertNotEqual(SenderTerminalReason.revokedByMac, .repeatedlyRefused)
        XCTAssertNotEqual(SenderTerminalReason.credentialRemoved, .credentialChanged)
        XCTAssertEqual(
            SenderTerminalReason.failure(.hardwareFailure(hwFailure)),
            .failure(.hardwareFailure(hwFailure))
        )
        XCTAssertNotEqual(SenderTerminalReason.failure(.localBoundaryViolation), .failure(.captureStoppedUnexpectedly))
        XCTAssertEqual(hwFailure.diagnosticSummary, "hardware_error (OSStatus:-10863)")
        XCTAssertEqual(startFailure.diagnosticSummary, "session_busy (OSStatus:560030580)")
        XCTAssertEqual(
            SenderTerminalReason.failure(.hardwareFailure(hwFailure)).diagnosticSummary,
            "hardware_failure:hardware_error (OSStatus:-10863)"
        )
        XCTAssertEqual(
            SenderTerminalReason.failure(.captureStartFailed(startFailure)).diagnosticSummary,
            "capture_start_failed:session_busy (OSStatus:560030580)"
        )
        for domain in CaptureErrorDomain.allCases {
            XCTAssertEqual(CaptureErrorDomain(allowlisted: domain.rawValue), domain)
        }
        XCTAssertNil(CaptureErrorDomain(allowlisted: "com.untrusted.100.64.0.1"))
        XCTAssertNil(CaptureErrorDetail(allowlistedDomain: "com.untrusted.secret", code: 42))
        for category in CaptureFailureCategory.allCases {
            XCTAssertFalse(category.displayText.isEmpty)
            XCTAssertFalse(category.diagnosticName.isEmpty)
        }

        Self.assertSendable(PairingRemovalResult.self)
        let remNil = PairingRemovalResult.removed(activeRevision: nil)
        let remKeep = PairingRemovalResult.removed(activeRevision: revision)
        let notFoundNil = PairingRemovalResult.notFound(activeRevision: nil)
        let notFoundKeep = PairingRemovalResult.notFound(activeRevision: revision)
        XCTAssertTrue(remNil.didRemove)
        XCTAssertNil(remNil.activeRevision)
        XCTAssertTrue(remKeep.didRemove)
        XCTAssertEqual(remKeep.activeRevision, revision)
        XCTAssertFalse(notFoundNil.didRemove)
        XCTAssertNil(notFoundNil.activeRevision)
        XCTAssertFalse(notFoundKeep.didRemove)
        XCTAssertEqual(notFoundKeep.activeRevision, revision)
        XCTAssertNotEqual(remKeep, notFoundKeep)

        Self.assertSendable(Alarm.self)
        Self.assertSendable(LinkEvent.self)
        Self.assertSendable(LinkEffect.self)
        Self.assertSendable(Event.self)
        Self.assertSendable(Effect.self)
        Self.assertSendable(Slot.self)
        Self.assertSendable(Slot.Phase.self)
        Self.assertSendable(MachineState.self)

        let format = PCMFormat(sampleRate: 48_000, channels: 1)
        let timing = StreamTiming(format, buffer: 0.01, latency: 0.005)
        XCTAssertEqual(timing.format, format)
        XCTAssertEqual(timing.ioBufferSeconds, 0.01)
        XCTAssertEqual(timing.latencySeconds, 0.005)
        XCTAssertEqual(StreamEvent.willStart(timing, onDevice: true), .willStart(timing, onDevice: true))
        XCTAssertNotEqual(StreamEvent.willStop, .willStart(timing, onDevice: false))
    }

    func testTimingConstantsMatchProtocol() {
        // Wire-protocol limits and timers
        XCTAssertEqual(Timing.minFrameLength, 1)
        XCTAssertEqual(Timing.maxFrameLength, 65_536)
        XCTAssertEqual(Timing.deviceIDBytes, 16)
        XCTAssertEqual(Timing.sessionIDBytes, 16)
        XCTAssertEqual(Timing.nonceBytes, 16)
        XCTAssertEqual(Timing.ephemeralKeyBytes, 32)
        XCTAssertEqual(Timing.pairingKeyBytes, 32)
        XCTAssertEqual(Timing.tagBytes, 32)
        XCTAssertEqual(Timing.pairingCodeLength, 12)
        XCTAssertEqual(Timing.minNameBytes, 1)
        XCTAssertEqual(Timing.maxNameBytes, 64)
        XCTAssertEqual(Timing.minSDPBytes, 1)
        XCTAssertEqual(Timing.maxSDPBytes, 65_485)
        XCTAssertEqual(Timing.maxFrameLength - 1 - 16 - 2 - 32, Timing.maxSDPBytes)
        XCTAssertEqual(Timing.maxControlMessageBytes, 512)

        XCTAssertEqual(Timing.defaultPort, 47_611)
        XCTAssertEqual(Timing.minPort, 1)
        XCTAssertEqual(Timing.maxPort, 65_535)

        XCTAssertEqual(Timing.maxPendingConnections, 8)
        XCTAssertEqual(Timing.maxPendingConnectionsPerSource, 4)
        XCTAssertEqual(Timing.maxConcurrentPairingExchanges, 1)
        XCTAssertEqual(Timing.maxPairingFailuresPerSource, 5)
        XCTAssertEqual(Timing.maxPairingFailuresTotal, 20)

        XCTAssertEqual(Timing.frameWaitTimeoutMs, 5_000)
        XCTAssertEqual(Timing.pairingCodeLifetimeMs, 600_000)
        XCTAssertEqual(Timing.pendingCredentialLifetimeMs, 600_000)

        // Sender timers and limits
        XCTAssertEqual(Timing.senderOpenTimeoutMs, 3_000)
        XCTAssertEqual(Timing.senderConnectStaggerMs, 400)
        XCTAssertEqual(Timing.senderMaxParallelConnects, 3)
        XCTAssertEqual(Timing.senderNegotiationTimeoutMs, 2_500)
        XCTAssertEqual(Timing.senderVerifyTimeoutMs, 3_000)
        XCTAssertEqual(Timing.senderRetryDelayMs, 500)
        XCTAssertEqual(Timing.senderAdvisoryRetryDelayMs, 5_000)
        XCTAssertEqual(Timing.senderRefusalHaltCount, 3)
        XCTAssertEqual(Timing.senderRefusalHaltSpanMs, 15_000)
        XCTAssertEqual(Timing.senderSnapshotIntervalMs, 1_000)
        XCTAssertEqual(Timing.senderSendingIndicatorMaxAudioAgeMs, 1_500)
        XCTAssertEqual(Timing.senderReportDeadlineMs, 3_000)
        XCTAssertEqual(Timing.senderAudioDeadlineMs, 3_000)
        XCTAssertEqual(Timing.senderEchoedSnapshotMaxAgeMs, 3_000)

        // Receiver timers and limits (Mac audio deadline stays 1500 ms)
        XCTAssertEqual(Timing.receiverRecheckIntervalMs, 30_000)
        XCTAssertEqual(Timing.receiverAnswerTimeoutMs, 2_000)
        XCTAssertEqual(Timing.receiverVerifyTimeoutMs, 5_000)
        XCTAssertEqual(Timing.receiverHealthIntervalMs, 500)
        XCTAssertEqual(Timing.receiverSenderDeadlineMs, 3_000)
        XCTAssertEqual(Timing.receiverAudioDeadlineMs, 1_500)
        XCTAssertEqual(Timing.receiverDropTimeoutMs, 60_000)
        XCTAssertEqual(Timing.receiverOutputRetryDelayMs, 2_000)
        XCTAssertEqual(Timing.receiverOutputStopDelayMs, 5_000)
        XCTAssertEqual(Timing.receiverRaceHealthAckMaxAgeMs, 1_500)
        XCTAssertEqual(Timing.receiverSnapshotMaxAgeMs, 3_000)
    }

    func testProtocolSignaturesCompile() {
        struct StubMachine: Machine {
            var state = MachineState()
            mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect] {
                switch event {
                case .stop:
                    state.wanted = false
                    return [.cancelPairing]
                default:
                    _ = nowMs
                    _ = newID
                    return []
                }
            }
        }

        final class StubStore: PairingStore {
            func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) { ([], nil, nil) }
            func stage(_ record: PeerRecord, expires: Date) throws {}
            func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord {
                throw SignalFailure.notRecognised
            }
            func replaceLocal(_ record: PeerRecord) throws {}
            func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult {
                .notFound(activeRevision: nil)
            }
        }

        final class StubCaptureStream: AudioCaptureStream {
            var format = PCMFormat(sampleRate: 48_000, channels: 1)
            var state: CaptureState = .off
            var onState: (@MainActor (CaptureState) -> Void)?
            var onFormatChange: (@Sendable (PCMFormat) -> Void)?
            var sink: CaptureSink?
            var muted = false
            var levelDBFS: Float = -120
            var categoryGuardCount = 0
            var timing: StreamTiming { StreamTiming(format, buffer: 0.01, latency: 0.005) }
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            func start(_ settings: CaptureSettings) throws {}
            func apply(_ settings: CaptureSettings) {}
            func retryNow() {}
            func stop() {}
            func replaceSink(_ sink: CaptureSink?) { self.sink = sink }
        }

        final class StubOutput: LoopbackOutput {
            var levelDBFS: Float = -120
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            func replacePull(_ pull: PlayoutPull?) {}
            func setRunning(_ running: Bool, token: UInt64) {}
        }

        var machine: any Machine = StubMachine()
        XCTAssertEqual(machine.step(.stop, nowMs: 10, newID: UUID.init), [.cancelPairing])
        let store: any PairingStore = StubStore()
        XCTAssertTrue((try? store.load().active.isEmpty) == true)
        let capture: any AudioCaptureStream = StubCaptureStream()
        capture.replaceSink(nil)
        XCTAssertEqual(capture.timing.format.sampleRate, 48_000)
        let output: any LoopbackOutput = StubOutput()
        output.setRunning(false, token: 1)
        XCTAssertEqual(output.levelDBFS, -120)
    }
}
