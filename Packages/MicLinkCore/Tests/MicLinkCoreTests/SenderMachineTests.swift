// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class SenderMachineTests: XCTestCase {
    // MARK: - Helpers

    /// Starts sender, reaches running, opens, creates, prepares, negotiates, applies, verifies, opens ctl,
    /// and promotes B -> healthy A with `rx = 1` and `output = true`.
    private func makeConnectedSender(
        startMs: UInt64 = 1_000,
        muted: Bool = false
    ) -> (driver: MachineDriver<SenderMachine>, epoch: UInt64, linkID: UUID) {
        var driver = MachineDriver(SenderMachine(), startMs: startMs)
        if muted {
            driver.sendRaw(.mute(true))
        }
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: startMs + 5)
        driver.sendRaw(.capture(epoch, .running), at: startMs + 10)
        let linkID = driver.machine.state.staged!.id

        driver.sendRaw(.link(epoch: epoch, id: linkID, .opened(.success(TestFixtures.boundary))), at: startMs + 20)
        driver.sendRaw(.link(epoch: epoch, id: linkID, .created(.success(()))), at: startMs + 30)
        driver.sendRaw(.link(epoch: epoch, id: linkID, .prepared(.success(TestFixtures.offerSDP))), at: startMs + 40)
        driver.sendRaw(.link(epoch: epoch, id: linkID, .negotiated(.success(TestFixtures.answerSDP))), at: startMs + 50)
        driver.sendRaw(.link(epoch: epoch, id: linkID, .applied(.success(()))), at: startMs + 60)
        driver.sendRaw(.link(epoch: epoch, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: startMs + 70)
        driver.sendRaw(.link(epoch: epoch, id: linkID, .channelOpen), at: startMs + 80)
        driver.sendRaw(
            .link(epoch: epoch, id: linkID, .control(.health(seq: 1, ack: 1, rx: 1, selected: true, output: true))),
            at: startMs + 120
        )

        XCTAssertEqual(driver.machine.state.active?.id, linkID)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(driver.machine.isConnected)
        return (driver, epoch, linkID)
    }

    /// Drives a newly allocated staged B through opening -> verifying with ctl ready.
    private func verifyStagedB(
        in driver: inout MachineDriver<SenderMachine>,
        baseMs: UInt64
    ) -> UUID {
        let epoch = driver.machine.state.epoch
        let bID = driver.machine.state.staged!.id
        driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: baseMs + 10)
        driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: baseMs + 20)
        driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: baseMs + 30)
        driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: baseMs + 40)
        driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: baseMs + 50)
        driver.sendRaw(.link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: baseMs + 60)
        driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: baseMs + 70)
        return bID
    }

    // MARK: - Row 1: Start while stopped

    func testRow1_StartRequiresForegroundAndCredentialAndIgnoresRepeatedStart() {
        var driver = MachineDriver(SenderMachine(), startMs: 100)

        // Missing foreground -> rejected without starting.
        let noFgEffects = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.epoch, 0)
        XCTAssertTrue(noFgEffects.contains { if case .notify = $0 { return true }; return false })
        XCTAssertNotNil(driver.machine.state.message)

        // Foreground true, but missing credential -> rejected without starting.
        driver.sendRaw(.foreground(true))
        let noCredEffects = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.epoch, 0)
        XCTAssertTrue(noCredEffects.contains { if case .notify = $0 { return true }; return false })

        // Credential revision mismatch -> rejected.
        driver.sendRaw(.credential(active: TestFixtures.revision2))
        _ = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        XCTAssertFalse(driver.machine.state.wanted)

        // Saved mute is preserved into Start (requested permission first, then capture starts on grant while active).
        driver.sendRaw(.mute(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        let startEffects = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        XCTAssertTrue(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.epoch, 1)
        XCTAssertEqual(driver.machine.state.permission, .pending)
        XCTAssertFalse(driver.machine.state.captureStarted)
        XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1)
        XCTAssertEqual(driver.machine.state.peer, TestFixtures.peerID)
        XCTAssertEqual(startEffects, [.requestPermission(1)])
        XCTAssertNil(driver.machine.state.staged)

        // Repeated Start while wanted is ignored.
        let repeatEffects = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        XCTAssertTrue(repeatEffects.isEmpty)
        XCTAssertEqual(driver.machine.state.epoch, 1)

        // Grant while active starts capture with saved mute.
        let permEffects = driver.sendRaw(.permission(1, granted: true), at: 120)
        XCTAssertEqual(driver.machine.state.permission, .granted)
        XCTAssertTrue(driver.machine.state.captureStarted)
        XCTAssertEqual(permEffects, [.start(1, TestFixtures.settings, muted: true)])

        // First running seeks immediately.
        let runningEffects = driver.sendRaw(.capture(1, .running), at: 150)
        let staged = driver.machine.state.staged
        XCTAssertNotNil(staged)
        XCTAssertEqual(staged?.phase, .opening)
        XCTAssertEqual(driver.machine.connectionStatus, .connecting)
        XCTAssertTrue(runningEffects.linkEffects(for: staged?.id).contains { $0.effect == .open(device: TestFixtures.peerID, revision: TestFixtures.revision1) })
        let openAlarms = runningEffects.armedAlarms(kind: .open)
        XCTAssertEqual(openAlarms.count, 1)
        XCTAssertEqual(openAlarms.first?.dueMs, 150 + Timing.senderOpenTimeoutMs)
    }

    // MARK: - Row 2: Stop, credential changed, startFailed, terminal capture states

    func testRow2_StopHaltsRetainsMuteAndCredentialAndAdvancesEpoch() {
        var (driver, oldEpoch, linkID) = makeConnectedSender(muted: true)

        let effects = driver.sendRaw(.stop, at: 2_000)
        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.epoch, oldEpoch + 1)
        XCTAssertNil(driver.machine.state.active)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(driver.machine.state.alarms.isEmpty)
        XCTAssertTrue(driver.machine.state.muted)
        XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1)
        XCTAssertEqual(driver.machine.connectionStatus, .stopped)

        // Cleanup effects must carry the old epoch.
        XCTAssertTrue(effects.contains(.stop(oldEpoch)))
        XCTAssertTrue(effects.linkEffects(for: linkID).contains { $0.epoch == oldEpoch && $0.effect == .gate(false) })
        XCTAssertTrue(effects.linkEffects(for: linkID).contains { $0.epoch == oldEpoch && $0.effect == .close })
        XCTAssertTrue(effects.sentControls(for: linkID).contains {
            if case .bye(_, reason: "stop") = $0 { return true }
            return false
        })

        // Stale events carrying old epoch are ignored.
        XCTAssertTrue(driver.sendRaw(.capture(oldEpoch, .running), at: 2_010).isEmpty)
        XCTAssertTrue(driver.sendRaw(.link(epoch: oldEpoch, id: linkID, .closed(.timeout)), at: 2_020).isEmpty)
    }

    func testRow2_CredentialChangedHaltsAndUpdatesActiveRevision() {
        var (driver, oldEpoch, _) = makeConnectedSender()

        // Same revision is a no-op.
        XCTAssertTrue(driver.sendRaw(.credential(active: TestFixtures.revision1), at: 2_000).isEmpty)
        XCTAssertTrue(driver.machine.state.wanted)

        // Changed revision halts and stores the new revision.
        let effects = driver.sendRaw(.credential(active: TestFixtures.revision2), at: 2_100)
        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision2)
        XCTAssertEqual(driver.machine.state.epoch, oldEpoch + 1)
        XCTAssertTrue(effects.contains(.stop(oldEpoch)))
        XCTAssertNotNil(driver.machine.state.message)

        // Store errors surface without changing live credential or halting.
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision2), at: 2_200)
        let storeErrEffects = driver.sendRaw(.storeFailed("keychain locked"), at: 2_250)
        XCTAssertTrue(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision2)
        XCTAssertEqual(storeErrEffects, [.notify("keychain locked")])
    }

    func testRow2_StartFailedAndAllTerminalCaptureStatesHalt() {
        let hwFailure = CaptureFailure(
            category: .hardwareError,
            detail: CaptureErrorDetail(domain: .osStatus, code: -10863)
        )
        let terminalStates: [CaptureEvent] = [
            .permissionDenied,
            .needsUserStart,
            .hardwareFailure(hwFailure),
            .off,
        ]

        for terminal in terminalStates {
            var (driver, oldEpoch, _) = makeConnectedSender()
            let effects = driver.sendRaw(.capture(oldEpoch, terminal), at: 2_000)
            XCTAssertFalse(driver.machine.state.wanted, "Expected halt for \(terminal)")
            XCTAssertEqual(driver.machine.state.epoch, oldEpoch + 1)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertTrue(effects.contains(.stop(oldEpoch)))
            XCTAssertNotNil(driver.machine.state.message)
        }

        // startFailed halts immediately with fixed category display text.
        var driver = MachineDriver(SenderMachine(), startMs: 0)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 10)
        let startFailure = CaptureFailure(
            category: .audioUnitFailed,
            detail: CaptureErrorDetail(domain: .osStatus, code: -10863)
        )
        let failEffects = driver.sendRaw(.startFailed(epoch, startFailure), at: 50)
        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.epoch, epoch + 1)
        XCTAssertEqual(driver.machine.state.message, CaptureFailureCategory.audioUnitFailed.displayText)
        XCTAssertEqual(driver.machine.terminalReason, .failure(.captureStartFailed(startFailure)))
        XCTAssertTrue(failEffects.contains(.stop(epoch)))
        XCTAssertTrue(failEffects.contains(.notify(CaptureFailureCategory.audioUnitFailed.displayText)))
    }

    func testStopAtEveryAwaitPhaseCleansUpCompletely() {
        let phasesToTest = [
            "waitingForPermission",
            "waitingForActivation",
            "waitingForFirstRunning",
            "opening",
            "creating",
            "preparing",
            "negotiating",
            "applying",
            "verifying",
            "connected",
            "retryArmed",
        ]

        for phase in phasesToTest {
            var driver = MachineDriver(SenderMachine(), startMs: 100)
            driver.sendRaw(.foreground(true))
            driver.sendRaw(.credential(active: TestFixtures.revision1))
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
            let epoch = driver.machine.state.epoch

            if phase == "waitingForActivation" {
                driver.sendRaw(.foreground(false), at: 102)
                driver.sendRaw(.permission(epoch, granted: true), at: 105)
                XCTAssertEqual(driver.machine.state.permission, .granted)
                XCTAssertFalse(driver.machine.state.captureStarted)
            } else if phase != "waitingForPermission" {
                driver.sendRaw(.permission(epoch, granted: true), at: 105)
            }

            if !["waitingForPermission", "waitingForActivation", "waitingForFirstRunning"].contains(phase) {
                driver.sendRaw(.capture(epoch, .running), at: 110)
            }
            if let bID = driver.machine.state.staged?.id {
                if ["creating", "preparing", "negotiating", "applying", "verifying", "connected"].contains(phase) {
                    driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 120)
                }
                if ["preparing", "negotiating", "applying", "verifying", "connected"].contains(phase) {
                    driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 130)
                }
                if ["negotiating", "applying", "verifying", "connected"].contains(phase) {
                    driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 140)
                }
                if ["applying", "verifying", "connected"].contains(phase) {
                    driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 150)
                }
                if ["verifying", "connected"].contains(phase) {
                    driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: 160)
                    driver.sendRaw(.link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: 170)
                    driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 180)
                }
                if phase == "connected" {
                    driver.sendRaw(.link(epoch: epoch, id: bID, .control(.health(seq: 1, ack: 1, rx: 1, selected: true, output: true))), at: 200)
                }
                if phase == "retryArmed" {
                    driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.failure(.timeout))), at: 120)
                    XCTAssertTrue(driver.machine.state.hasAlarm(kind: .retry, link: nil))
                }
            }

            let stopEffects = driver.sendRaw(.stop, at: 300)
            XCTAssertFalse(driver.machine.state.wanted, "Failed stop at phase \(phase)")
            XCTAssertNil(driver.machine.state.active, "Active leaked at phase \(phase)")
            XCTAssertNil(driver.machine.state.staged, "Staged leaked at phase \(phase)")
            XCTAssertTrue(driver.machine.state.alarms.isEmpty, "Alarms leaked at phase \(phase)")
            XCTAssertTrue(driver.pendingAlarms.isEmpty, "Scheduled alarms leaked at phase \(phase)")
            XCTAssertEqual(driver.machine.state.epoch, epoch + 1, "Epoch not advanced at phase \(phase)")
            XCTAssertTrue(stopEffects.contains(.stop(epoch)), "Missing stop effect at phase \(phase)")
        }
    }

    // MARK: - Row 3: Capture callbacks & known pauses

    func testRow3_KnownPauseCancelsAudioKeepsReportAndReturnToRunningRearmsAudio() {
        var (driver, epoch, linkID) = makeConnectedSender(startMs: 1_000)

        let reportAlarmBefore = driver.machine.state.alarm(kind: .report, link: linkID)!
        let snapshotAlarmBefore = driver.machine.state.alarm(kind: .snapshot, link: linkID)!

        // Duplicate running does not reset any timer or send duplicate snapshot.
        let dupEffects = driver.sendRaw(.capture(epoch, .running), at: 1_200)
        XCTAssertTrue(dupEffects.isEmpty)
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: linkID), reportAlarmBefore)

        // Enter known pause: cancels audio, clears lastAudio, keeps report & snapshot intact, sends snapshot immediately.
        let pauseEffects = driver.sendRaw(.capture(epoch, .interrupted), at: 1_300)
        XCTAssertNil(driver.machine.state.alarm(kind: .audio, link: linkID))
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: linkID), reportAlarmBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .snapshot, link: linkID), snapshotAlarmBefore)
        XCTAssertNil(driver.machine.state.active?.lastAudio)
        XCTAssertFalse(driver.machine.isSending)
        XCTAssertTrue(pauseEffects.cancelledAlarms(kind: .audio).count == 1)
        XCTAssertEqual(
            pauseEffects.sentControls(for: linkID),
            [.state(seq: 2, ack: 1, capture: "interrupted", muted: false, muteRev: 0)]
        )
        XCTAssertEqual(driver.machine.state.active?.proofFloor, 2)

        // Pause renews incumbent on reports alone (rx does not advance).
        let renewEffects = driver.sendRaw(
            .link(epoch: epoch, id: linkID, .control(.health(seq: 2, ack: 2, rx: 1, selected: true, output: true))),
            at: 1_500
        )
        XCTAssertEqual(renewEffects.armedAlarms(kind: .report).first?.dueMs, 1_500 + Timing.senderReportDeadlineMs)
        XCTAssertTrue(renewEffects.armedAlarms(kind: .audio).isEmpty)
        XCTAssertTrue(driver.machine.isConnected)

        // Return to running: resets baseline, arms audio deadline (3000 ms), sends snapshot immediately, keeps snapshot schedule.
        let resumeEffects = driver.sendRaw(.capture(epoch, .running), at: 1_800)
        XCTAssertEqual(resumeEffects.armedAlarms(kind: .audio).first?.dueMs, 1_800 + Timing.senderAudioDeadlineMs)
        XCTAssertEqual(driver.machine.state.alarm(kind: .snapshot, link: linkID), snapshotAlarmBefore)
        XCTAssertEqual(
            resumeEffects.sentControls(for: linkID),
            [.state(seq: 3, ack: 2, capture: "running", muted: false, muteRev: 0)]
        )
        XCTAssertEqual(driver.machine.state.active?.proofFloor, 3)

        // Retry needsForeground on foreground entry.
        driver.sendRaw(.foreground(false), at: 1_850)
        driver.sendRaw(.capture(epoch, .needsForeground), at: 1_900)
        let fgEffects = driver.sendRaw(.foreground(true), at: 1_950)
        XCTAssertTrue(fgEffects.contains(.retryCapture(epoch)))
    }

    // MARK: - Row 4: Mute change

    func testRow4_MutePersistsAppliesPublishesAndStillRequiresRTP() {
        var (driver, epoch, linkID) = makeConnectedSender(startMs: 1_000)
        let snapshotAlarmBefore = driver.machine.state.alarm(kind: .snapshot, link: linkID)!
        let audioAlarmBefore = driver.machine.state.alarm(kind: .audio, link: linkID)!

        let muteEffects = driver.sendRaw(.mute(true), at: 1_200)
        XCTAssertTrue(driver.machine.state.muted)
        XCTAssertFalse(driver.machine.isSending)
        XCTAssertTrue(muteEffects.contains(.mute(epoch, true)))
        XCTAssertEqual(
            muteEffects.sentControls(for: linkID),
            [.state(seq: 2, ack: 1, capture: "running", muted: true, muteRev: 1)]
        )
        // Schedule intact and audio deadline still active while running muted!
        XCTAssertEqual(driver.machine.state.alarm(kind: .snapshot, link: linkID), snapshotAlarmBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: linkID), audioAlarmBefore)

        // Audio deadline still fires while running muted and triggers recovery!
        let fired = driver.sendRaw(.fired(epoch: epoch, audioAlarmBefore), at: audioAlarmBefore.dueMs)
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertTrue(driver.machine.isSeeking)
        XCTAssertNotNil(driver.machine.state.staged)
        XCTAssertTrue(driver.machine.state.muted) // mute preserved into recovery!
        XCTAssertFalse(fired.isEmpty)
    }

    // MARK: - Rows 5, 6, 7, 8: Seeking, Open, Negotiation chain, Failure & Retry

    func testRows5To8_NegotiationChainFailureAndVerifyTimeoutWithoutICE() {
        var driver = MachineDriver(SenderMachine(), startMs: 0)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 5)
        driver.sendRaw(.capture(epoch, .running), at: 10)

        // Attempt 1: open times out at 1500 ms -> dispose B, arm retry 500 ms.
        let b1 = driver.machine.state.staged!.id
        let openAlarm = driver.machine.state.alarm(kind: .open, link: b1)!
        XCTAssertEqual(openAlarm.dueMs, 10 + Timing.senderOpenTimeoutMs)
        let openTimeoutEffects = driver.sendRaw(.fired(epoch: epoch, openAlarm), at: openAlarm.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(openTimeoutEffects.linkEffects(for: b1).contains { $0.effect == .close })
        let retryAlarm = openTimeoutEffects.armedAlarms(kind: .retry).first!
        XCTAssertEqual(retryAlarm.dueMs, openAlarm.dueMs + Timing.senderRetryDelayMs)

        // Attempt 2: retry fires -> open succeeds -> negotiation times out at 2500 ms.
        driver.sendRaw(.fired(epoch: epoch, retryAlarm), at: retryAlarm.dueMs)
        let b2 = driver.machine.state.staged!.id
        XCTAssertNotEqual(b1, b2)
        let openedEffects = driver.sendRaw(.link(epoch: epoch, id: b2, .opened(.success(TestFixtures.boundary))), at: retryAlarm.dueMs + 50)
        XCTAssertEqual(driver.machine.state.staged?.phase, .creating)
        XCTAssertTrue(openedEffects.cancelledAlarms(kind: .open).count == 1)
        let negAlarm = openedEffects.armedAlarms(kind: .negotiation).first!
        XCTAssertEqual(negAlarm.dueMs, retryAlarm.dueMs + 50 + Timing.senderNegotiationTimeoutMs)

        let negTimeoutEffects = driver.sendRaw(.fired(epoch: epoch, negAlarm), at: negAlarm.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(negTimeoutEffects.linkEffects(for: b2).contains { $0.effect == .close })
        let retry2 = negTimeoutEffects.armedAlarms(kind: .retry).first!

        // Attempt 3: reaches verifying without ICE -> verify timeout shows possible UDP restriction.
        driver.sendRaw(.fired(epoch: epoch, retry2), at: retry2.dueMs)
        let b3 = driver.machine.state.staged!.id
        driver.sendRaw(.link(epoch: epoch, id: b3, .opened(.success(TestFixtures.boundary))), at: retry2.dueMs + 10)
        driver.sendRaw(.link(epoch: epoch, id: b3, .created(.success(()))), at: retry2.dueMs + 20)
        driver.sendRaw(.link(epoch: epoch, id: b3, .prepared(.success(TestFixtures.offerSDP))), at: retry2.dueMs + 30)
        driver.sendRaw(.link(epoch: epoch, id: b3, .negotiated(.success(TestFixtures.answerSDP))), at: retry2.dueMs + 40)
        let appliedEffects = driver.sendRaw(.link(epoch: epoch, id: b3, .applied(.success(()))), at: retry2.dueMs + 50)
        XCTAssertEqual(driver.machine.state.staged?.phase, .verifying)
        XCTAssertEqual(driver.machine.connectionStatus, .verifying)
        let verifyAlarm = appliedEffects.armedAlarms(kind: .verify).first!
        XCTAssertEqual(verifyAlarm.dueMs, retry2.dueMs + 50 + Timing.senderVerifyTimeoutMs)

        let verifyTimeoutEffects = driver.sendRaw(.fired(epoch: epoch, verifyAlarm), at: verifyAlarm.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(verifyTimeoutEffects.contains {
            if case let .notify(msg) = $0 { return msg.localizedCaseInsensitiveContains("UDP") }
            return false
        })
    }

    // MARK: - Row 9: Reject, RejectPlain & Advisory Refusals

    func testRow9_NotRecognisedAdvisoryRetryAndHaltWithoutErasingKey() {
        var driver = MachineDriver(SenderMachine(), startMs: 0)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 0)
        driver.sendRaw(.capture(epoch, .running), at: 0)

        // Plain busy / plain version use ordinary 500 ms retry and do not record refusal.
        let b0 = driver.machine.state.staged!.id
        let plainBusyEffects = driver.sendRaw(.link(epoch: epoch, id: b0, .opened(.failure(.plainBusy))), at: 100)
        XCTAssertTrue(driver.machine.state.refusals.isEmpty)
        XCTAssertFalse(driver.machine.state.advisoryRetry)
        let r0 = plainBusyEffects.armedAlarms(kind: .retry).first!
        XCTAssertEqual(r0.dueMs, 100 + Timing.senderRetryDelayMs)

        // Attempt 1 notRecognised at t=1000 -> advisory 5 s retry.
        driver.sendRaw(.fired(epoch: epoch, r0), at: 900)
        let b1 = driver.machine.state.staged!.id
        let e1 = driver.sendRaw(.link(epoch: epoch, id: b1, .opened(.failure(.notRecognised))), at: 1_000)
        XCTAssertEqual(driver.machine.state.refusals.count, 1)
        XCTAssertTrue(driver.machine.state.advisoryRetry)
        let r1 = e1.armedAlarms(kind: .retry).first!
        XCTAssertEqual(r1.dueMs, 1_000 + Timing.senderAdvisoryRetryDelayMs)

        // Path change & foreground entry preserve advisory delay (Row 10).
        XCTAssertTrue(driver.sendRaw(.pathChanged, at: 2_000).isEmpty)
        XCTAssertTrue(driver.sendRaw(.foreground(true), at: 2_100).isEmpty)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.alarm(kind: .retry, link: nil), r1)

        // Attempt 2 notRecognised at t=7000 -> count 2, span 6000 (< 15000).
        driver.sendRaw(.fired(epoch: epoch, r1), at: 6_500)
        let b2 = driver.machine.state.staged!.id
        let e2 = driver.sendRaw(.link(epoch: epoch, id: b2, .opened(.failure(.notRecognised))), at: 7_000)
        XCTAssertEqual(driver.machine.state.refusals.count, 2)
        let r2 = e2.armedAlarms(kind: .retry).first!

        // Attempt 3 notRecognised at t=12500 -> count 3, span 11500 (< 15000) -> still retries!
        driver.sendRaw(.fired(epoch: epoch, r2), at: 12_100)
        let b3 = driver.machine.state.staged!.id
        let e3 = driver.sendRaw(.link(epoch: epoch, id: b3, .opened(.failure(.notRecognised))), at: 12_500)
        XCTAssertTrue(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.refusals.count, 3)
        let r3 = e3.armedAlarms(kind: .retry).first!

        // Attempt 4 notRecognised at t=17600 -> count 4 >= 3, span 16600 >= 15000 -> HALTS with exact message, keeps key!
        driver.sendRaw(.fired(epoch: epoch, r3), at: 17_550)
        let b4 = driver.machine.state.staged!.id
        let e4 = driver.sendRaw(.link(epoch: epoch, id: b4, .opened(.failure(.notRecognised))), at: 17_600)
        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.message, "Pair again or tap Start to retry")
        XCTAssertTrue(e4.contains(.notify("Pair again or tap Start to retry")))
        XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1) // Never erase key!
    }

    func testRow9_AuthenticatedRejectClearsAdvisoryHistory() {
        var driver = MachineDriver(SenderMachine(), startMs: 0)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 0)
        driver.sendRaw(.capture(epoch, .running), at: 0)

        let b1 = driver.machine.state.staged!.id
        let e1 = driver.sendRaw(.link(epoch: epoch, id: b1, .opened(.failure(.notRecognised))), at: 100)
        XCTAssertEqual(driver.machine.state.refusals.count, 1)
        let r1 = e1.armedAlarms(kind: .retry).first!

        // Next attempt reaches negotiation and receives authenticated Reject (.busy) -> clears refusal history!
        driver.sendRaw(.fired(epoch: epoch, r1), at: r1.dueMs)
        let b2 = driver.machine.state.staged!.id
        driver.sendRaw(.link(epoch: epoch, id: b2, .opened(.success(TestFixtures.boundary))), at: r1.dueMs + 10)
        driver.sendRaw(.link(epoch: epoch, id: b2, .created(.success(()))), at: r1.dueMs + 20)
        driver.sendRaw(.link(epoch: epoch, id: b2, .prepared(.success(TestFixtures.offerSDP))), at: r1.dueMs + 30)
        let busyEffects = driver.sendRaw(.link(epoch: epoch, id: b2, .negotiated(.failure(.busy))), at: r1.dueMs + 40)
        XCTAssertTrue(driver.machine.state.refusals.isEmpty)
        XCTAssertFalse(driver.machine.state.advisoryRetry)
        XCTAssertEqual(busyEffects.armedAlarms(kind: .retry).first?.dueMs, r1.dueMs + 40 + Timing.senderRetryDelayMs)
    }

    // MARK: - Row 10: Path change / foreground expedites ordinary retry

    func testRow10_PathChangeAndForegroundExpediteOrdinaryRetry() {
        var driver = MachineDriver(SenderMachine(), startMs: 0)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 5)
        driver.sendRaw(.capture(epoch, .running), at: 10)

        let b1 = driver.machine.state.staged!.id
        driver.sendRaw(.link(epoch: epoch, id: b1, .opened(.failure(.timeout))), at: 50)
        XCTAssertTrue(driver.machine.state.hasAlarm(kind: .retry, link: nil))

        // Path change expedites ordinary retry immediately.
        let pathEffects = driver.sendRaw(.pathChanged, at: 100)
        XCTAssertNotNil(driver.machine.state.staged)
        XCTAssertNil(driver.machine.state.alarm(kind: .retry, link: nil))
        XCTAssertTrue(pathEffects.cancelledAlarms(kind: .retry).count == 1)

        // Foreground stores even while stopped.
        driver.sendRaw(.stop, at: 200)
        driver.sendRaw(.foreground(false), at: 210)
        XCTAssertFalse(driver.machine.state.foreground)
        driver.sendRaw(.foreground(true), at: 220)
        XCTAssertTrue(driver.machine.state.foreground)
    }

    // MARK: - Rows 11, 12, 13, 14, 15: Snapshots, Health, Watchdogs, Races

    func testRows11And12_BufferedControlsDuringApplyingAndSnapshotCadence() {
        var driver = MachineDriver(SenderMachine(), startMs: 1_000)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 1_005)
        driver.sendRaw(.capture(epoch, .running), at: 1_010)
        let bID = driver.machine.state.staged!.id

        driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
        driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
        driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
        driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)

        // Transport + channelOpen + initial health (ack: 0, since Sender has sent 0 states yet) arrive DURING .applying!
        // Must NOT gate open or send snapshots before .applied(.success)!
        let tEffects = driver.sendRaw(
            .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)),
            at: 1_055
        )
        XCTAssertTrue(tEffects.isEmpty)
        let cEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 1_056)
        XCTAssertTrue(cEffects.isEmpty)
        let earlyCtrl = driver.sendRaw(
            .link(epoch: epoch, id: bID, .control(.health(seq: 1, ack: 0, rx: 3, selected: false, output: true))),
            at: 1_058
        )
        XCTAssertTrue(earlyCtrl.isEmpty)

        // Now .applied(.success) arrives -> replays buffered health (seen=1, rx=3) BEFORE opening gate & starting monitoring,
        // so Sender's first state echoes ack=1!
        let applyEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: 1_060)
        XCTAssertTrue(applyEffects.linkEffects(for: bID).contains { $0.effect == .gate(true) })
        XCTAssertEqual(driver.machine.state.staged?.id, bID)
        XCTAssertEqual(driver.machine.state.staged?.seen, 1)
        XCTAssertEqual(driver.machine.state.staged?.rx, 3)
        XCTAssertTrue(applyEffects.sentControls(for: bID).contains {
            if case .state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0) = $0 { return true }
            return false
        })

        // Next health echoing seq=1 with advancing rx promotes B immediately!
        _ = driver.sendRaw(
            .link(epoch: epoch, id: bID, .control(.health(seq: 2, ack: 1, rx: 4, selected: true, output: true))),
            at: 1_080
        )
        XCTAssertEqual(driver.machine.state.active?.id, bID)
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertEqual(driver.machine.state.active?.rx, 4)

        // Late snapshot timer runs once and rearms from NOW without catch-up!
        let snapAlarm = driver.machine.state.alarm(kind: .snapshot, link: bID)!
        XCTAssertEqual(snapAlarm.dueMs, 1_060 + Timing.senderSnapshotIntervalMs)
        let lateSnapEffects = driver.sendRaw(.fired(epoch: epoch, snapAlarm), at: 5_000)
        let nextSnap = lateSnapEffects.armedAlarms(kind: .snapshot).first!
        XCTAssertEqual(nextSnap.dueMs, 5_000 + Timing.senderSnapshotIntervalMs)
    }

    func testRow12_BufferedControlsDiscardedOnApplyFailure() {
        var driver = MachineDriver(SenderMachine(), startMs: 1_000)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 1_005)
        driver.sendRaw(.capture(epoch, .running), at: 1_010)
        let bID = driver.machine.state.staged!.id

        driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
        driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
        driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
        driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
        driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 1_055)
        driver.sendRaw(.link(epoch: epoch, id: bID, .control(.health(seq: 1, ack: 0, rx: 1, selected: true, output: true))), at: 1_056)

        // Apply fails -> buffered control discarded, B closed, retry armed.
        let failEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.failure(.malformed))), at: 1_060)
        XCTAssertNil(driver.machine.state.active)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(failEffects.linkEffects(for: bID).contains { $0.effect == .close })
        XCTAssertEqual(failEffects.armedAlarms(kind: .retry).count, 1)
    }

    func testRows13To15_RaceBothWinnersAndUnselectedBIgnored() {
        // Case 1: B wins over stalled A.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            let reportAlarmBefore = driver.machine.state.alarm(kind: .report, link: aID)!

            // Audio deadline expires on A -> A unhealthy, report watchdog stays independent, B allocated immediately.
            let expireEffects = driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            XCTAssertFalse(driver.machine.isConnected)
            XCTAssertTrue(driver.machine.isSeeking)
            XCTAssertEqual(driver.machine.connectionStatus, .recovering)
            XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportAlarmBefore)
            XCTAssertNil(driver.machine.state.alarm(kind: .audio, link: aID)) // Do not repeatedly arm expired watchdog!
            XCTAssertNotNil(driver.machine.state.staged)
            // Recovery entry sent immediate state on A and bumped proofFloor.
            XCTAssertFalse(expireEffects.sentControls(for: aID).isEmpty)

            let bID = verifyStagedB(in: &driver, baseMs: audioAlarm.dueMs + 10)

            // Unselected B health does NOT promote B or close A!
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.health(seq: 1, ack: 1, rx: 0, selected: false, output: true))),
                at: audioAlarm.dueMs + 100
            )
            XCTAssertEqual(driver.machine.state.active?.id, aID)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)

            // Selected B health with advancing rx promotes B and closes A!
            let winEffects = driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.health(seq: 2, ack: 1, rx: 5, selected: true, output: true))),
                at: audioAlarm.dueMs + 150
            )
            XCTAssertEqual(driver.machine.state.active?.id, bID)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.isConnected)
            XCTAssertFalse(driver.machine.isSeeking)
            XCTAssertTrue(winEffects.linkEffects(for: aID).contains { $0.effect == .close })
            XCTAssertTrue(winEffects.cancelledAlarms(kind: .verify).count == 1)
            // Winner keeps its watchdogs.
            XCTAssertNotNil(driver.machine.state.alarm(kind: .report, link: bID))
            XCTAssertNotNil(driver.machine.state.alarm(kind: .audio, link: bID))
        }

        // Case 2: A wins back over incomplete B (requires echo >= proofFloor!).
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = driver.machine.state.staged!.id
            let proofFloor = driver.machine.state.active!.proofFloor
            XCTAssertGreaterThan(proofFloor, 1)

            // Health on A echoing OLDER seq (< proofFloor) must NOT win back; updates baseline only!
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 1, rx: 50, selected: true, output: true))),
                at: audioAlarm.dueMs + 50
            )
            XCTAssertFalse(driver.machine.isConnected)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.active?.baseline, 50)

            // Health on A echoing proofFloor with rx == 50 (no advance above baseline) still not proof!
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 3, ack: proofFloor, rx: 50, selected: true, output: true))),
                at: audioAlarm.dueMs + 100
            )
            XCTAssertFalse(driver.machine.isConnected)

            // Health on A echoing proofFloor with rx == 55 (> 50) -> A wins and closes incomplete B!
            let aWinEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 4, ack: proofFloor, rx: 55, selected: true, output: true))),
                at: audioAlarm.dueMs + 150
            )
            XCTAssertEqual(driver.machine.state.active?.id, aID)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.isConnected)
            XCTAssertTrue(aWinEffects.linkEffects(for: bID).contains { $0.effect == .close })
        }
    }

    // MARK: - Stale Health, Protocol Errors, Revocation Bye, Verification Loss & Boundary Mismatch

    func testStaleHealthAndProtocolErrors() {
        // Stale echoed snapshot (> 3000 ms old) does not renew deadlines.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let reportBefore = driver.machine.state.alarm(kind: .report, link: aID)!
            let staleEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 1, rx: 10, selected: true, output: true))),
                at: 1_080 + Timing.senderEchoedSnapshotMaxAgeMs + 1
            )
            XCTAssertTrue(staleEffects.isEmpty)
            XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportBefore)
            XCTAssertEqual(driver.machine.state.active?.baseline, 10)
        }

        // Stale seq is dropped silently.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let dropEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 1, ack: 1, rx: 10, selected: true, output: true))),
                at: 1_200
            )
            XCTAssertTrue(dropEffects.isEmpty)
            XCTAssertEqual(driver.machine.state.active?.rx, 1)
        }

        // Decreasing rx closes link and seeks immediately.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            driver.sendRaw(.link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 1, rx: 10, selected: true, output: true))), at: 1_200)
            let errEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 3, ack: 1, rx: 9, selected: true, output: true))),
                at: 1_300
            )
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNotNil(driver.machine.state.staged)
            XCTAssertTrue(errEffects.linkEffects(for: aID).contains { $0.effect == .close })
        }

        // Future ack closes link.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let errEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 99, rx: 5, selected: true, output: true))),
                at: 1_200
            )
            XCTAssertNil(driver.machine.state.active)
            XCTAssertTrue(errEffects.linkEffects(for: aID).contains { $0.effect == .close })
        }

        // Wrong direction (.state on Sender) closes link.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let errEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.state(seq: 2, ack: 1, capture: "running", muted: false, muteRev: 0))),
                at: 1_200
            )
            XCTAssertNil(driver.machine.state.active)
            XCTAssertTrue(errEffects.linkEffects(for: aID).contains { $0.effect == .close })
        }

        // authenticated bye("revoked") on a current link halts Sender immediately without erasing credential.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let revEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.bye(seq: 2, reason: "revoked"))),
                at: 1_200
            )
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1)
            XCTAssertTrue(revEffects.contains(.stop(epoch)))
            XCTAssertTrue(revEffects.linkEffects(for: aID).contains { $0.effect == .gate(false) })
            XCTAssertTrue(revEffects.linkEffects(for: aID).contains { $0.effect == .close })
            XCTAssertTrue(revEffects.contains {
                if case let .notify(msg) = $0 {
                    return msg.localizedCaseInsensitiveContains("revoked") && msg.contains("pair again or tap Start")
                }
                return false
            })
        }
    }

    func testSharedTable_TransientICELossGatesWithoutRecoveryAndRequiresNewProof() {
        var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
        let reportAlarm = driver.machine.state.alarm(kind: .report, link: aID)!
        let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!

        // Lose ICE -> gate(false), suppress healthy/sending, keep deadlines running, do NOT start seeking!
        let lossEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: false, dtlsConnected: true, selected: TestFixtures.boundary)),
            at: 1_300
        )
        XCTAssertTrue(lossEffects.linkEffects(for: aID).contains { $0.effect == .gate(false) })
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSending)
        XCTAssertFalse(driver.machine.isSeeking)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportAlarm)
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioAlarm)

        // Progress while unverified is ignored for renewal (updates baseline only).
        let unverifiedHealth = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 1, rx: 10, selected: true, output: true))),
            at: 1_400
        )
        XCTAssertTrue(unverifiedHealth.isEmpty)
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertEqual(driver.machine.state.active?.baseline, 10)

        // Re-verify -> gate(true), timers untouched, still requires new proof!
        let reverifyEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)),
            at: 1_500
        )
        XCTAssertEqual(reverifyEffects, [.link(epoch: epoch, id: aID, .gate(true))])
        XCTAssertFalse(driver.machine.isConnected)

        // New fresh selected proof with rx > 10 restores healthy without any reconnect!
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 3, ack: 1, rx: 15, selected: true, output: true))),
            at: 1_600
        )
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertTrue(driver.machine.isSending)
    }

    func testSharedTable_BoundaryMismatchLocalHaltsRemoteClosesLinkOnly() {
        // Remote mismatch closes A and seeks immediately, counting violation.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let effects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.remoteMismatchBoundary)),
                at: 1_300
            )
            XCTAssertTrue(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.state.violations, 1)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNotNil(driver.machine.state.staged)
            XCTAssertTrue(effects.linkEffects(for: aID).contains { $0.effect == .close })
        }

        // Local IP mismatch halts sender completely, counting violation.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let effects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.localIPMismatchBoundary)),
                at: 1_300
            )
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.state.violations, 1)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertTrue(effects.contains(.stop(epoch)))
        }

        // Local interface index mismatch also halts sender.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            _ = driver.sendRaw(
                .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.localIndexMismatchBoundary)),
                at: 1_300
            )
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.state.violations, 1)
        }
    }

    // MARK: - Early, Late, Cancelled & Token Reuse Timers

    func testEarlyLateCancelledAndStaleTokenTimers() {
        var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)

        let reportAlarm = driver.machine.state.alarm(kind: .report, link: aID)!

        // Early wake (100 ms before dueMs): rearms for exact same dueMs with new token, does NOT expire!
        let earlyEffects = driver.sendRaw(.fired(epoch: epoch, reportAlarm), at: reportAlarm.dueMs - 100)
        XCTAssertTrue(driver.machine.isConnected)
        let rearmed = earlyEffects.armedAlarms(kind: .report).first!
        XCTAssertEqual(rearmed.dueMs, reportAlarm.dueMs)
        XCTAssertNotEqual(rearmed.token, reportAlarm.token)

        // Reuse of old token is ignored!
        XCTAssertTrue(driver.sendRaw(.fired(epoch: epoch, reportAlarm), at: reportAlarm.dueMs - 90).isEmpty)
        XCTAssertTrue(driver.machine.isConnected)

        // Wrong epoch is ignored!
        XCTAssertTrue(driver.sendRaw(.fired(epoch: epoch + 99, rearmed), at: reportAlarm.dueMs - 80).isEmpty)
        XCTAssertTrue(driver.machine.isConnected)

        // Cancelled timer (via fresh health replacing reportAlarm): old token ignored even after dueMs!
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 1, rx: 5, selected: true, output: true))),
            at: reportAlarm.dueMs - 50
        )
        XCTAssertTrue(driver.sendRaw(.fired(epoch: epoch, rearmed), at: reportAlarm.dueMs + 10).isEmpty)
        XCTAssertTrue(driver.machine.isConnected)

        // Late expiry runs once at current time (audio alarm fires 2000 ms late).
        let currentAudio = driver.machine.state.alarm(kind: .audio, link: aID)!
        let lateTime = currentAudio.dueMs + 2_000
        let lateEffects = driver.sendRaw(.fired(epoch: epoch, currentAudio), at: lateTime)
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertEqual(driver.machine.state.seekingSince, lateTime)
        let bID = driver.machine.state.staged!.id
        XCTAssertEqual(lateEffects.armedAlarms(kind: .open).first?.dueMs, lateTime + Timing.senderOpenTimeoutMs)

        // Firing the same audio alarm again is ignored.
        XCTAssertTrue(driver.sendRaw(.fired(epoch: epoch, currentAudio), at: lateTime + 10).isEmpty)
        XCTAssertEqual(driver.machine.state.staged?.id, bID)
    }

    func testActiveLinkLossKeepsBIfPresentOtherwiseSeeksImmediately() {
        // Case A: A closes with no B -> seeks immediately.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let effects = driver.sendRaw(.link(epoch: epoch, id: aID, .closed(.timeout)), at: 2_000)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNotNil(driver.machine.state.staged)
            XCTAssertTrue(effects.linkEffects(for: aID).contains { $0.effect == .close })
        }

        // Case B: A closes while B is already opening -> keeps B untouched!
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = driver.machine.state.staged!.id

            let effects = driver.sendRaw(.link(epoch: epoch, id: aID, .closed(.timeout)), at: audioAlarm.dueMs + 50)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertTrue(effects.linkEffects(for: bID).isEmpty)
        }
    }

    func testAllKnownPausesPausedInitialSetupAndPausedDisconnect() {
        // Initial setup while paused: B becomes incumbent only when Mac reports selected=true.
        var driver = MachineDriver(SenderMachine(), startMs: 1_000)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 1_005)
        driver.sendRaw(.capture(epoch, .running), at: 1_010)
        let bID = driver.machine.state.staged!.id

        // Enter known pause before B finishes negotiating.
        let pauses: [CaptureEvent] = [
            .starting,
            .recovering,
            .noInputAvailable,
            .microphoneCoveredOrMuted,
            .needsForeground,
            .interrupted,
        ]
        for (idx, pause) in pauses.enumerated() {
            driver.sendRaw(.capture(epoch, pause), at: 1_012 + UInt64(idx))
            XCTAssertTrue(driver.machine.state.wanted, "Known pause \(pause) must not halt")
        }

        driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
        driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
        driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
        driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
        driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: 1_060)
        driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 1_070) // channelOpen BEFORE transport!
        let verifyReady = driver.sendRaw(
            .link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)),
            at: 1_080
        )
        // Ready while paused: arms report (3000 ms) and snapshot (1000 ms), NO audio alarm!
        XCTAssertEqual(verifyReady.armedAlarms(kind: .report).first?.dueMs, 1_080 + Timing.senderReportDeadlineMs)
        XCTAssertEqual(verifyReady.armedAlarms(kind: .snapshot).first?.dueMs, 1_080 + Timing.senderSnapshotIntervalMs)
        XCTAssertTrue(verifyReady.armedAlarms(kind: .audio).isEmpty)

        // Unselected health while paused does NOT promote B.
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .control(.health(seq: 1, ack: 1, rx: 0, selected: false, output: true))),
            at: 1_100
        )
        XCTAssertNil(driver.machine.state.active)

        // Selected health while paused promotes B -> A (phase .paused)!
        driver.sendRaw(
            .link(epoch: epoch, id: bID, .control(.health(seq: 2, ack: 1, rx: 0, selected: true, output: true))),
            at: 1_150
        )
        XCTAssertEqual(driver.machine.state.active?.id, bID)
        XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSending)

        // Paused disconnect: report deadline expires on paused A -> marks unhealthy and seeks immediately!
        let reportAlarm = driver.machine.state.alarm(kind: .report, link: bID)!
        driver.sendRaw(.fired(epoch: epoch, reportAlarm), at: reportAlarm.dueMs)
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertTrue(driver.machine.isSeeking)
        XCTAssertNotNil(driver.machine.state.staged)
    }

    func testStagedBFailuresAtEveryStepAndDeadlinesOnB() {
        // Test failure at created, prepared, negotiated (plainVersion / noCandidate / internalError / badTag),
        // plus report and audio deadlines expiring on staged B.
        var driver = MachineDriver(SenderMachine(), startMs: 0)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 5)
        driver.sendRaw(.capture(epoch, .running), at: 10)

        // 1. created(.failure(.internalError))
        var b = driver.machine.state.staged!.id
        driver.sendRaw(.link(epoch: epoch, id: b, .opened(.success(TestFixtures.boundary))), at: 20)
        let e1 = driver.sendRaw(.link(epoch: epoch, id: b, .created(.failure(.internalError))), at: 30)
        XCTAssertNil(driver.machine.state.staged)
        var r = e1.armedAlarms(kind: .retry).first!

        // 2. prepared(.failure(.noCandidate))
        driver.sendRaw(.fired(epoch: epoch, r), at: r.dueMs)
        b = driver.machine.state.staged!.id
        driver.sendRaw(.link(epoch: epoch, id: b, .opened(.success(TestFixtures.boundary))), at: r.dueMs + 10)
        driver.sendRaw(.link(epoch: epoch, id: b, .created(.success(()))), at: r.dueMs + 20)
        let e2 = driver.sendRaw(.link(epoch: epoch, id: b, .prepared(.failure(.noCandidate))), at: r.dueMs + 30)
        XCTAssertNil(driver.machine.state.staged)
        r = e2.armedAlarms(kind: .retry).first!

        // 3. negotiated(.failure(.plainVersion)) and (.badTag)
        for failure in [SignalFailure.plainVersion, .badTag] {
            driver.sendRaw(.fired(epoch: epoch, r), at: r.dueMs)
            b = driver.machine.state.staged!.id
            driver.sendRaw(.link(epoch: epoch, id: b, .opened(.success(TestFixtures.boundary))), at: r.dueMs + 10)
            driver.sendRaw(.link(epoch: epoch, id: b, .created(.success(()))), at: r.dueMs + 20)
            driver.sendRaw(.link(epoch: epoch, id: b, .prepared(.success(TestFixtures.offerSDP))), at: r.dueMs + 30)
            let ef = driver.sendRaw(.link(epoch: epoch, id: b, .negotiated(.failure(failure))), at: r.dueMs + 40)
            XCTAssertNil(driver.machine.state.staged)
            r = ef.armedAlarms(kind: .retry).first!
        }

        // 4. Report deadline expires on verifying B -> fails B, arms 500 ms retry.
        driver.sendRaw(.fired(epoch: epoch, r), at: r.dueMs)
        b = verifyStagedB(in: &driver, baseMs: r.dueMs + 10)
        let bReport = driver.machine.state.alarm(kind: .report, link: b)!
        let bRepFail = driver.sendRaw(.fired(epoch: epoch, bReport), at: bReport.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(bRepFail.linkEffects(for: b).contains { $0.effect == .close })
        r = bRepFail.armedAlarms(kind: .retry).first!

        // 5. Audio deadline expires on verifying B -> fails B, arms 500 ms retry.
        driver.sendRaw(.fired(epoch: epoch, r), at: r.dueMs)
        b = verifyStagedB(in: &driver, baseMs: r.dueMs + 10)
        let bAudio = driver.machine.state.alarm(kind: .audio, link: b)!
        let bAudFail = driver.sendRaw(.fired(epoch: epoch, bAudio), at: bAudio.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(bAudFail.linkEffects(for: b).contains { $0.effect == .close })
    }

    // MARK: - Path change invalidates stale pair evidence & gates off

    func testPathChangedInvalidatesSelectedEvidenceGatesOffAndPreservesWatchdogs() {
        var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)

        let reportAlarmBefore = driver.machine.state.alarm(kind: .report, link: aID)!
        let audioAlarmBefore = driver.machine.state.alarm(kind: .audio, link: aID)!
        let snapshotAlarmBefore = driver.machine.state.alarm(kind: .snapshot, link: aID)!
        XCTAssertTrue(driver.machine.isSending)
        XCTAssertTrue(driver.machine.state.active?.isVerified == true)

        // Path change introduces tunnel uncertainty: must invalidate selected evidence and gate off immediately.
        let pathEffects = driver.sendRaw(.pathChanged, at: 1_300)
        XCTAssertTrue(pathEffects.linkEffects(for: aID).contains { $0.effect == .gate(false) })
        XCTAssertNil(driver.machine.state.active?.selected)
        XCTAssertFalse(driver.machine.state.active?.isVerified ?? true)
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSending)
        // Must NOT start recovery solely on path uncertainty and must preserve existing watchdog deadlines.
        XCTAssertFalse(driver.machine.isSeeking)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportAlarmBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioAlarmBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .snapshot, link: aID), snapshotAlarmBefore)

        // Health arriving before fresh positive transport evidence cannot reopen gate or restore healthy.
        let staleHealthEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 1, rx: 10, selected: true, output: true))),
            at: 1_400
        )
        XCTAssertTrue(staleHealthEffects.isEmpty)
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSending)

        // Fresh positive transport evidence reopens gate without restarting watchdog timers.
        let reverifyEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)),
            at: 1_500
        )
        XCTAssertEqual(reverifyEffects, [.link(epoch: epoch, id: aID, .gate(true))])
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportAlarmBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioAlarmBefore)
        XCTAssertFalse(driver.machine.isConnected)

        // New advancing selected health after re-verification restores connected & sending.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 3, ack: 1, rx: 15, selected: true, output: true))),
            at: 1_600
        )
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertTrue(driver.machine.isSending)

        // Also verify pathChanged gates off a verified staged B alongside stalled A while preserving B's verify deadline.
        let audioAlarm2 = driver.machine.state.alarm(kind: .audio, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, audioAlarm2), at: audioAlarm2.dueMs)
        let bID = verifyStagedB(in: &driver, baseMs: audioAlarm2.dueMs + 10)
        let bVerifyBefore = driver.machine.state.alarm(kind: .verify, link: bID)!
        let bReportBefore = driver.machine.state.alarm(kind: .report, link: bID)!
        let bAudioBefore = driver.machine.state.alarm(kind: .audio, link: bID)!

        let dualPathEffects = driver.sendRaw(.pathChanged, at: audioAlarm2.dueMs + 100)
        XCTAssertTrue(dualPathEffects.linkEffects(for: aID).contains { $0.effect == .gate(false) })
        XCTAssertTrue(dualPathEffects.linkEffects(for: bID).contains { $0.effect == .gate(false) })
        XCTAssertNil(driver.machine.state.active?.selected)
        XCTAssertNil(driver.machine.state.staged?.selected)
        XCTAssertEqual(driver.machine.state.alarm(kind: .verify, link: bID), bVerifyBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: bID), bReportBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: bID), bAudioBefore)
    }

    // MARK: - Sending indicator requires post-resumption RTP advance within 1.5 s

    func testSendingIndicatorRequiresPostResumptionAdvanceAnd1500msFreshness() {
        var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
        XCTAssertTrue(driver.machine.isSending)

        // Pause healthy incumbent A.
        driver.sendRaw(.capture(epoch, .interrupted), at: 1_300)
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSending)
        // Renew paused incumbent so A remains healthy.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 2, rx: 1, selected: true, output: true))),
            at: 1_500
        )

        // Resume to running at t=1800: lastAudio is cleared, audio watchdog armed for 3000 ms.
        // isSending MUST stay false until actual post-resumption RTP advances!
        let resumeEffects = driver.sendRaw(.capture(epoch, .running), at: 1_800)
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertEqual(driver.machine.state.active?.phase, .verifying)
        XCTAssertFalse(driver.machine.isSending, "Resuming from pause without RTP advance must not claim sending")
        XCTAssertFalse(driver.machine.isSending(at: 1_800))
        XCTAssertEqual(resumeEffects.armedAlarms(kind: .audio).first?.dueMs, 1_800 + Timing.senderAudioDeadlineMs)

        // Pre-resumption echo (ack=2 < proofFloor=3) even with higher rx updates baseline only; isSending stays false.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 3, ack: 2, rx: 4, selected: true, output: true))),
            at: 1_900
        )
        XCTAssertFalse(driver.machine.isSending)

        // Post-resumption echo (ack=3 == proofFloor) with NO rx advance (rx == 4): isSending stays false.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 4, ack: 3, rx: 4, selected: true, output: true))),
            at: 1_950
        )
        XCTAssertFalse(driver.machine.isSending)

        // Post-resumption RTP advance (rx=5 > 4) at t=2000 turns isSending true and arms 3000 ms audio watchdog.
        let advEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 5, ack: 3, rx: 5, selected: true, output: true))),
            at: 2_000
        )
        XCTAssertEqual(driver.machine.state.active?.phase, .receiving)
        XCTAssertTrue(driver.machine.isSending)
        XCTAssertTrue(driver.machine.isSending(at: 3_500))
        XCTAssertFalse(driver.machine.isSending(at: 3_501))
        let audioWatchdog = advEffects.armedAlarms(kind: .audio).first!
        XCTAssertEqual(audioWatchdog.dueMs, 2_000 + Timing.senderAudioDeadlineMs)

        // At t=3500 (exactly 1500 ms since lastAudio=2000) with no new advance yet, still within 1.5 s.
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 6, ack: 3, rx: 5, selected: true, output: true))),
            at: 3_500
        )
        XCTAssertTrue(driver.machine.isSending)

        // At t=3501 (1501 ms > 1500 ms) with no RTP advance: isSending MUST turn false,
        // while A stays connected and the 3000 ms recovery watchdog (due at 5000) stays armed!
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 7, ack: 3, rx: 5, selected: true, output: true))),
            at: 3_501
        )
        XCTAssertFalse(driver.machine.isSending, "Sending indicator must turn false after 1500 ms without RTP progress")
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSeeking)
        XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioWatchdog)

        // At t=5000, the 3000 ms recovery watchdog fires and begins recovery.
        driver.sendRaw(.fired(epoch: epoch, audioWatchdog), at: audioWatchdog.dueMs)
        XCTAssertFalse(driver.machine.isConnected)
        XCTAssertTrue(driver.machine.isSeeking)
        XCTAssertNotNil(driver.machine.state.staged)
    }

    // MARK: - CaptureState.recovering treated like starting (known pause)

    func testCaptureStateRecoveringTreatedAsKnownPause() {
        var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
        let reportBefore = driver.machine.state.alarm(kind: .report, link: aID)!
        let snapshotBefore = driver.machine.state.alarm(kind: .snapshot, link: aID)!

        // Entering .recovering behaves identically to .starting: cancels audio, preserves report/snapshot,
        // sends wire name "recovering", never starts a new link.
        let recEffects = driver.sendRaw(.capture(epoch, .recovering), at: 1_300)
        XCTAssertTrue(driver.machine.state.wanted)
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSeeking)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertEqual(driver.machine.state.active?.phase, .paused)
        XCTAssertNil(driver.machine.state.alarm(kind: .audio, link: aID))
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportBefore)
        XCTAssertEqual(driver.machine.state.alarm(kind: .snapshot, link: aID), snapshotBefore)
        XCTAssertFalse(driver.machine.isSending)
        XCTAssertEqual(
            recEffects.sentControls(for: aID),
            [.state(seq: 2, ack: 1, capture: CaptureStateWireName.name(for: .recovering), muted: false, muteRev: 0)]
        )

        // Renews on reports alone while .recovering without advancing rx.
        let renewEffects = driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 2, rx: 1, selected: true, output: true))),
            at: 1_600
        )
        XCTAssertEqual(renewEffects.armedAlarms(kind: .report).first?.dueMs, 1_600 + Timing.senderReportDeadlineMs)
        XCTAssertTrue(renewEffects.armedAlarms(kind: .audio).isEmpty)
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertFalse(driver.machine.isSeeking)

        // Transitioning .recovering -> .starting keeps report deadline and publishes changed snapshot without seeking.
        let reportAfterRenew = driver.machine.state.alarm(kind: .report, link: aID)!
        let startEffects = driver.sendRaw(.capture(epoch, .starting), at: 1_700)
        XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportAfterRenew)
        XCTAssertEqual(
            startEffects.sentControls(for: aID),
            [.state(seq: 3, ack: 2, capture: CaptureStateWireName.name(for: .starting), muted: false, muteRev: 0)]
        )

        // Returning to .running rearms audio deadline and requires post-resumption RTP advance for isSending.
        let resumeEffects = driver.sendRaw(.capture(epoch, .running), at: 1_900)
        XCTAssertEqual(resumeEffects.armedAlarms(kind: .audio).first?.dueMs, 1_900 + Timing.senderAudioDeadlineMs)
        XCTAssertFalse(driver.machine.isSending)
        driver.sendRaw(
            .link(epoch: epoch, id: aID, .control(.health(seq: 3, ack: 4, rx: 2, selected: true, output: true))),
            at: 2_000
        )
        XCTAssertTrue(driver.machine.isConnected)
        XCTAssertTrue(driver.machine.isSending)
        XCTAssertEqual(driver.machine.state.active?.id, aID)
    }

    // MARK: - Single open effect with 3000 ms open timeout & Timing sending age

    func testOpenAttemptEmitsSingleOpenEffectWith3000msTimeoutAndUsesTimingSendingAge() {
        XCTAssertEqual(SenderMachine.sendingIndicatorMaxAudioAgeMs, Timing.senderSendingIndicatorMaxAudioAgeMs)
        XCTAssertEqual(Timing.senderSendingIndicatorMaxAudioAgeMs, 1_500)
        XCTAssertEqual(Timing.senderOpenTimeoutMs, 3_000)

        var driver = MachineDriver(SenderMachine(), startMs: 1_000)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let epoch = driver.machine.state.epoch
        driver.sendRaw(.permission(epoch, granted: true), at: 1_050)

        // Starting to seek emits exactly ONE .open effect (staggering lives in signalling client)
        // and arms .open for 3000 ms.
        let seekEffects = driver.sendRaw(.capture(epoch, .running), at: 1_100)
        let b1 = driver.machine.state.staged!.id
        let openEffects = seekEffects.linkEffects(for: b1).filter {
            if case .open = $0.effect { return true }
            return false
        }
        XCTAssertEqual(openEffects.count, 1)
        XCTAssertEqual(openEffects.first?.effect, .open(device: TestFixtures.peerID, revision: TestFixtures.revision1))
        let openAlarm1 = seekEffects.armedAlarms(kind: .open).first!
        XCTAssertEqual(openAlarm1.dueMs, 1_100 + 3_000)

        // Completing open at 2600 ms (past old 1500 ms timeout, within new 3000 ms timeout) succeeds cleanly!
        let openedEffects = driver.sendRaw(.link(epoch: epoch, id: b1, .opened(.success(TestFixtures.boundary))), at: 3_700)
        XCTAssertEqual(driver.machine.state.staged?.phase, .creating)
        XCTAssertEqual(openedEffects.cancelledAlarms(kind: .open), [openAlarm1])

        // Fail b1 during create -> retry -> attempt b2 times out at exactly 3000 ms.
        let failEffects = driver.sendRaw(.link(epoch: epoch, id: b1, .created(.failure(.internalError))), at: 3_750)
        let retryAlarm = failEffects.armedAlarms(kind: .retry).first!
        let retryEffects = driver.sendRaw(.fired(epoch: epoch, retryAlarm), at: retryAlarm.dueMs)
        let b2 = driver.machine.state.staged!.id
        let openAlarm2 = retryEffects.armedAlarms(kind: .open).first!
        XCTAssertEqual(openAlarm2.dueMs, retryAlarm.dueMs + 3_000)

        let timeoutEffects = driver.sendRaw(.fired(epoch: epoch, openAlarm2), at: openAlarm2.dueMs)
        XCTAssertNil(driver.machine.state.staged)
        XCTAssertTrue(timeoutEffects.linkEffects(for: b2).contains { $0.effect == .close })
        XCTAssertEqual(timeoutEffects.armedAlarms(kind: .retry).first?.dueMs, openAlarm2.dueMs + Timing.senderRetryDelayMs)
    }

    // MARK: - Unselected incumbent health never renews audio or paused report

    func testUnselectedIncumbentHealthNeverRenewsWatchdogsAndPreservesBVerify() {
        // Case A: Running incumbent A receives unselected health with advancing rx & fresh ack:
        // must retain rx as baseline, NOT update lastAudio, NOT renew audio/report watchdogs,
        // and expire within the original deadline to seek replacement B.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let reportBefore = driver.machine.state.alarm(kind: .report, link: aID)!
            let audioBefore = driver.machine.state.alarm(kind: .audio, link: aID)!
            let lastAudioBefore = driver.machine.state.active!.lastAudio

            // Fresh unselected health reports arrive repeatedly with advancing RTP counts.
            for stepIdx in 1...4 {
                let t = 1_500 + UInt64(stepIdx) * 500
                let effects = driver.sendRaw(
                    .link(
                        epoch: epoch,
                        id: aID,
                        .control(.health(seq: UInt64(1 + stepIdx), ack: 1, rx: UInt64(1 + stepIdx * 10), selected: false, output: true))
                    ),
                    at: t
                )
                XCTAssertTrue(effects.armedAlarms(kind: .audio).isEmpty, "Unselected health must not renew .audio on incumbent A")
                XCTAssertTrue(effects.armedAlarms(kind: .report).isEmpty, "Unselected health must not renew .report on incumbent A")
                XCTAssertEqual(driver.machine.state.alarm(kind: .audio, link: aID), audioBefore)
                XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportBefore)
                XCTAssertEqual(driver.machine.state.active?.baseline, UInt64(1 + stepIdx * 10), "Must retain unselected rx as baseline")
                XCTAssertEqual(driver.machine.state.active?.lastAudio, lastAudioBefore)
                XCTAssertFalse(driver.machine.isSending(at: t))
            }

            // Original deadline fires -> A becomes unhealthy and seeks B!
            driver.sendRaw(.fired(epoch: epoch, audioBefore), at: audioBefore.dueMs)
            XCTAssertFalse(driver.machine.isConnected)
            XCTAssertTrue(driver.machine.isSeeking)
            XCTAssertNotNil(driver.machine.state.staged)

            // Staged B preserves its independent .verify deadline when receiving unselected health.
            let bID = verifyStagedB(in: &driver, baseMs: audioBefore.dueMs + 10)
            let bVerifyBefore = driver.machine.state.alarm(kind: .verify, link: bID)!
            driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.health(seq: 1, ack: 1, rx: 5, selected: false, output: true))),
                at: audioBefore.dueMs + 200
            )
            XCTAssertEqual(driver.machine.state.alarm(kind: .verify, link: bID), bVerifyBefore)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
        }

        // Case B: Paused incumbent A also requires selected health for report renewal.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            driver.sendRaw(.capture(epoch, .recovering), at: 1_300)
            XCTAssertEqual(driver.machine.state.active?.phase, .paused)
            XCTAssertNil(driver.machine.state.alarm(kind: .audio, link: aID))

            // Renew once with selected: true so report deadline is set cleanly at 1_500 + 3_000.
            driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 2, ack: 2, rx: 1, selected: true, output: true))),
                at: 1_500
            )
            let reportBefore = driver.machine.state.alarm(kind: .report, link: aID)!

            // Unselected health during pause must NOT renew .report!
            let unselEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.health(seq: 3, ack: 2, rx: 1, selected: false, output: true))),
                at: 2_500
            )
            XCTAssertTrue(unselEffects.armedAlarms(kind: .report).isEmpty, "Paused incumbent A must require selected health for renewal")
            XCTAssertEqual(driver.machine.state.alarm(kind: .report, link: aID), reportBefore)

            // Report deadline expires -> paused A becomes unhealthy and seeks B!
            driver.sendRaw(.fired(epoch: epoch, reportBefore), at: reportBefore.dueMs)
            XCTAssertFalse(driver.machine.isConnected)
            XCTAssertTrue(driver.machine.isSeeking)
            XCTAssertNotNil(driver.machine.state.staged)
        }
    }

    // MARK: - SenderMachine owns mute, voice processing, and Bluetooth settings at all times

    func testSettingsOwnedWhileStoppedUsedAtStartAppliedWhileRunningAndRetainedAcrossStop() {
        var driver = MachineDriver(SenderMachine(), startMs: 1_000)

        // Default settings owned from initialization.
        XCTAssertEqual(driver.machine.state.captureSettings, CaptureSettings(voiceProcessing: .off, bluetoothMic: false))
        XCTAssertFalse(driver.machine.state.muted)

        // Changes while stopped store the wanted values without emitting apply/mute effects.
        let s1 = CaptureSettings(voiceProcessing: .on, bluetoothMic: false)
        XCTAssertTrue(driver.sendRaw(.settings(s1), at: 1_010).isEmpty)
        XCTAssertEqual(driver.machine.state.captureSettings, s1)

        let s2 = CaptureSettings(voiceProcessing: .on, bluetoothMic: true)
        XCTAssertTrue(driver.sendRaw(.settings(s2), at: 1_020).isEmpty)
        XCTAssertTrue(driver.sendRaw(.mute(true), at: 1_030).isEmpty)
        XCTAssertEqual(driver.machine.state.captureSettings, s2)
        XCTAssertTrue(driver.machine.state.muted)

        // Start requests permission first, then starts capture with the exact latest owned settings & mute.
        driver.sendRaw(.foreground(true), at: 1_040)
        driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_045)
        let reqEffects = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_050)
        let ep1 = driver.machine.state.epoch
        XCTAssertEqual(reqEffects, [.requestPermission(ep1)])
        let startEffects = driver.sendRaw(.permission(ep1, granted: true), at: 1_055)
        XCTAssertEqual(startEffects, [.start(ep1, s2, muted: true)])

        // Duplicate settings while running is a no-op (no spurious rebuild).
        XCTAssertTrue(driver.sendRaw(.settings(s2), at: 1_060).isEmpty)

        // Changing voice processing or Bluetooth while running emits .applySettings with capture epoch.
        let s3 = CaptureSettings(voiceProcessing: .off, bluetoothMic: true)
        let applyEffects = driver.sendRaw(.settings(s3), at: 1_070)
        XCTAssertEqual(applyEffects, [.applySettings(ep1, s3)])
        XCTAssertEqual(driver.machine.state.captureSettings, s3)

        let s4 = CaptureSettings(voiceProcessing: .off, bluetoothMic: false)
        let applyEffects2 = driver.sendRaw(.settings(s4), at: 1_080)
        XCTAssertEqual(applyEffects2, [.applySettings(ep1, s4)])
        XCTAssertEqual(driver.machine.state.captureSettings, s4)

        // Stop retains owned settings and mute; next Start uses them.
        _ = driver.sendRaw(.stop, at: 1_090)
        XCTAssertEqual(driver.machine.state.captureSettings, s4)
        XCTAssertTrue(driver.machine.state.muted)

        let s5 = CaptureSettings(voiceProcessing: .on, bluetoothMic: true)
        XCTAssertTrue(driver.sendRaw(.settings(s5), at: 1_100).isEmpty)
        let reqEffects2 = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_110)
        let ep2 = driver.machine.state.epoch
        XCTAssertEqual(reqEffects2, [.requestPermission(ep2)])
        let startEffects2 = driver.sendRaw(.permission(ep2, granted: true), at: 1_115)
        XCTAssertEqual(startEffects2, [.start(ep2, s5, muted: true)])
    }

    // MARK: - Explicit Permission & App Activity Lifecycle + Exhaustive 4! Orders

    func testSuspendedPermissionChangesAllThreeValuesAndWaitsForActivation() {
        var driver = MachineDriver(SenderMachine(), startMs: 1_000)
        driver.sendRaw(.foreground(true), at: 1_000)
        driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_000)

        // Initial values at Start tap: muted=false, voiceProcessing=.off, bluetoothMic=false.
        let req = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
        let ep = driver.machine.state.epoch
        XCTAssertEqual(req, [.requestPermission(ep)])
        XCTAssertEqual(driver.machine.state.permission, .pending)
        XCTAssertFalse(driver.machine.state.captureStarted)
        XCTAssertEqual(driver.machine.connectionStatus, .waitingForPermission)
        XCTAssertEqual(driver.machine.statusText, "Waiting for microphone permission")
        XCTAssertEqual(driver.machine.state.message, "Waiting for microphone permission")

        // While permission is suspended: app becomes inactive, and user changes all three values!
        XCTAssertTrue(driver.sendRaw(.foreground(false), at: 1_020).isEmpty)
        XCTAssertEqual(driver.machine.connectionStatus, .waitingForPermission)
        XCTAssertTrue(driver.sendRaw(.mute(true), at: 1_030).isEmpty)
        let updated = CaptureSettings(voiceProcessing: .on, bluetoothMic: true)
        XCTAssertTrue(driver.sendRaw(.settings(updated), at: 1_040).isEmpty)

        // Spurious capture callback before capture has started is ignored!
        XCTAssertTrue(driver.sendRaw(.capture(ep, .running), at: 1_045).isEmpty)
        XCTAssertNil(driver.machine.state.staged)

        // Permission returns granted while app is INACTIVE -> MUST NOT start yet; waits for activation!
        let grantWhileInactive = driver.sendRaw(.permission(ep, granted: true), at: 1_050)
        XCTAssertTrue(grantWhileInactive.isEmpty)
        XCTAssertEqual(driver.machine.state.permission, .granted)
        XCTAssertFalse(driver.machine.state.captureStarted)
        XCTAssertEqual(driver.machine.connectionStatus, .waitingForActivation)
        XCTAssertEqual(driver.machine.statusText, "Open SkyMic to start the microphone")
        XCTAssertEqual(driver.machine.state.message, "Open SkyMic to start the microphone")

        // Change Bluetooth again while granted & waiting for activation -> still no .applySettings yet!
        let finalSettings = CaptureSettings(voiceProcessing: .on, bluetoothMic: false)
        XCTAssertTrue(driver.sendRaw(.settings(finalSettings), at: 1_060).isEmpty)

        // App becomes active -> capture starts NOW with exact current values (finalSettings, muted: true)!
        let activateEffects = driver.sendRaw(.foreground(true), at: 1_070)
        XCTAssertEqual(activateEffects, [.start(ep, finalSettings, muted: true)])
        XCTAssertTrue(driver.machine.state.captureStarted)
        XCTAssertEqual(driver.machine.connectionStatus, .connecting)
        XCTAssertNil(driver.machine.state.message)

        // Duplicate permission or repeated activation must NOT emit a second .start!
        XCTAssertTrue(driver.sendRaw(.permission(ep, granted: true), at: 1_080).isEmpty)
        XCTAssertTrue(driver.sendRaw(.foreground(false), at: 1_090).isEmpty)
        XCTAssertTrue(driver.sendRaw(.foreground(true), at: 1_100).isEmpty)
    }

    func testPermissionDeniedHaltsAndSubsequentStartRetriesCleanly() {
        var driver = MachineDriver(SenderMachine(), startMs: 1_000)
        driver.sendRaw(.foreground(true), at: 1_000)
        driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_000)

        let req1 = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
        let ep1 = driver.machine.state.epoch
        XCTAssertEqual(req1, [.requestPermission(ep1)])

        // Even if app went inactive during the prompt, denial still halts cleanly with permissionDenied.
        XCTAssertTrue(driver.sendRaw(.foreground(false), at: 1_020).isEmpty)
        let denyEffects = driver.sendRaw(.permission(ep1, granted: false), at: 1_030)
        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.state.permission, .denied)
        XCTAssertEqual(driver.machine.state.capture, .permissionDenied)
        XCTAssertFalse(driver.machine.state.captureStarted)
        XCTAssertEqual(driver.machine.state.epoch, ep1 + 1)
        XCTAssertTrue(denyEffects.contains(.stop(ep1)))
        XCTAssertTrue(denyEffects.contains(.notify(CaptureState.permissionDenied.haltReason)))
        XCTAssertFalse(denyEffects.contains { if case .start = $0 { return true }; return false })

        // Returning to foreground after denial does NOT auto-start.
        XCTAssertTrue(driver.sendRaw(.foreground(true), at: 1_040).isEmpty)
        XCTAssertFalse(driver.machine.state.wanted)

        // User enables permission in Settings and taps Start again -> requests fresh permission and succeeds!
        let req2 = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_050)
        let ep2 = driver.machine.state.epoch
        XCTAssertEqual(req2, [.requestPermission(ep2)])
        XCTAssertEqual(driver.machine.state.permission, .pending)

        let grant2 = driver.sendRaw(.permission(ep2, granted: true), at: 1_060)
        XCTAssertEqual(grant2, [.start(ep2, TestFixtures.settings, muted: false)])
        XCTAssertEqual(driver.machine.state.permission, .granted)
        XCTAssertTrue(driver.machine.state.captureStarted)
    }

    // MARK: - Visible Waiting Statuses & Lost Permission Recovery on Activation

    func testWaitingStatusesAndActivationReconciliationRecoverLostPermissionAnswer() {
        // Case A: Lost permission completion recovered as GRANTED on activation without a second prompt or blind timer.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }

            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.mute(true), at: 1_005)
            let customSettings = CaptureSettings(voiceProcessing: .on, bluetoothMic: true)
            _ = step(.settings(customSettings), at: 1_006)

            let startEff = step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
            let ep = driver.machine.state.epoch
            XCTAssertEqual(startEff, [.requestPermission(ep)])
            XCTAssertEqual(driver.machine.connectionStatus, .waitingForPermission)
            XCTAssertEqual(driver.machine.statusText, "Waiting for microphone permission")
            XCTAssertEqual(driver.machine.state.message, "Waiting for microphone permission")
            XCTAssertTrue(driver.machine.state.alarms.isEmpty, "No blind timer may be armed for permission")

            // Repeated Start while pending is ignored (same epoch, no second prompt).
            XCTAssertTrue(step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_015).isEmpty)
            XCTAssertEqual(driver.machine.state.epoch, ep)

            // App resigns active (e.g. system prompt shown / user switched to Settings); original completion is LOST.
            XCTAssertTrue(step(.foreground(false), at: 1_020).isEmpty)
            XCTAssertEqual(driver.machine.connectionStatus, .waitingForPermission)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)

            // First activation while OS status is still undetermined: asks for current status WITHOUT a second prompt,
            // same epoch; adapter sends nothing -> stays waiting for microphone permission (never answers for user).
            let check1 = step(.foreground(true), at: 60_000)
            XCTAssertEqual(check1, [.checkPermissionStatus(ep)])
            XCTAssertFalse(check1.contains(.requestPermission(ep)), "Must never show a second prompt")
            XCTAssertEqual(driver.machine.state.epoch, ep)
            XCTAssertEqual(driver.machine.connectionStatus, .waitingForPermission)
            XCTAssertFalse(driver.machine.state.captureStarted)

            // User leaves and returns again after granting; activation asks status again (same epoch).
            XCTAssertTrue(step(.foreground(false), at: 65_000).isEmpty)
            let check2 = step(.foreground(true), at: 70_000)
            XCTAssertEqual(check2, [.checkPermissionStatus(ep)])

            // Adapter reports current OS status .granted -> recovers lost answer, starts capture ONCE with owned settings & mute!
            let recoverEff = step(.permission(ep, granted: true), at: 70_005)
            XCTAssertEqual(recoverEff, [.start(ep, customSettings, muted: true)])
            XCTAssertEqual(driver.machine.state.permission, .granted)
            XCTAssertTrue(driver.machine.state.captureStarted)
            XCTAssertEqual(driver.machine.connectionStatus, .connecting)
            XCTAssertNil(driver.machine.state.message)

            // Late completion from the original lost request is ignored (no duplicate .start).
            XCTAssertTrue(step(.permission(ep, granted: true), at: 70_500).isEmpty)
            XCTAssertTrue(step(.permission(ep, granted: false), at: 70_600).isEmpty)
            XCTAssertTrue(driver.machine.state.wanted)
        }

        // Case B: Lost permission completion recovered as DENIED on activation.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }

            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
            let ep = driver.machine.state.epoch
            _ = step(.foreground(false), at: 1_020)

            let checkEff = step(.foreground(true), at: 2_000)
            XCTAssertEqual(checkEff, [.checkPermissionStatus(ep)])

            let denyEff = step(.permission(ep, granted: false), at: 2_005)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.state.permission, .denied)
            XCTAssertEqual(driver.machine.state.capture, .permissionDenied)
            XCTAssertEqual(driver.machine.connectionStatus, .stopped)
            XCTAssertEqual(driver.machine.state.epoch, ep + 1)
            XCTAssertTrue(denyEff.contains(.stop(ep)))
            // Stale late answer from original request is ignored.
            XCTAssertTrue(step(.permission(ep, granted: true), at: 2_100).isEmpty)
        }

        // Case C: Stop while waiting for permission or waiting for activation invalidates epoch and clears waiting status.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            driver.sendRaw(.foreground(true), at: 1_000)
            driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
            let ep = driver.machine.state.epoch
            _ = driver.sendRaw(.foreground(false), at: 1_020)
            _ = driver.sendRaw(.permission(ep, granted: true), at: 1_030)
            XCTAssertEqual(driver.machine.connectionStatus, .waitingForActivation)
            XCTAssertEqual(driver.machine.statusText, "Open SkyMic to start the microphone")
            XCTAssertEqual(driver.machine.state.message, "Open SkyMic to start the microphone")

            let stopEff = driver.sendRaw(.stop, at: 1_040)
            XCTAssertEqual(stopEff, [.stop(ep)])
            XCTAssertEqual(driver.machine.connectionStatus, .stopped)
            XCTAssertNil(driver.machine.state.message)
            XCTAssertTrue(driver.sendRaw(.foreground(true), at: 1_050).isEmpty)
        }
    }

    func testBackgroundAndInterruptionRulesStayUnchangedAfterCaptureStarts() {
        var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)

        // Moving to background after capture started keeps capture & link running!
        XCTAssertTrue(driver.sendRaw(.foreground(false), at: 1_200).isEmpty)
        XCTAssertTrue(driver.machine.state.wanted)
        XCTAssertTrue(driver.machine.state.captureStarted)
        XCTAssertTrue(driver.machine.isConnected)

        // Interruption in background -> known pause; resumption in background works WITHOUT foreground!
        let intEffects = driver.sendRaw(.capture(epoch, .interrupted), at: 1_300)
        XCTAssertTrue(intEffects.cancelledAlarms(kind: .audio).count == 1)
        let resumeInBg = driver.sendRaw(.capture(epoch, .running), at: 1_500)
        XCTAssertEqual(resumeInBg.armedAlarms(kind: .audio).count, 1)
        XCTAssertFalse(resumeInBg.contains { if case .start = $0 { return true }; return false })

        // Background refusal (.needsForeground) -> retries capture when app becomes active (NOT a second .start!).
        driver.sendRaw(.capture(epoch, .needsForeground), at: 1_600)
        let fgEffects = driver.sendRaw(.foreground(true), at: 1_700)
        XCTAssertEqual(fgEffects, [.retryCapture(epoch)])
        XCTAssertEqual(driver.machine.state.active?.id, aID)
    }

    private static func allPermutations<T>(_ items: [T]) -> [[T]] {
        guard items.count > 1 else { return [items] }
        var result: [[T]] = []
        for i in items.indices {
            var rest = items
            let picked = rest.remove(at: i)
            for tail in allPermutations(rest) {
                result.append([picked] + tail)
            }
        }
        return result
    }

    func testAllTwentyFourOrdersOfMutePermissionActivityStopExhaustively() {
        enum Op: CaseIterable {
            case mute
            case permission
            case activity
            case halt
        }

        let perms = Self.allPermutations(Op.allCases)
        XCTAssertEqual(perms.count, 24)

        struct Family {
            let name: String
            let resignBeforeOps: Bool
            let activityBecomes: Bool
            let permissionGranted: Bool
            let haltEvent: Event
            let alsoChangeSettingsOnMute: Bool
        }

        let families: [Family] = [
            // Family 1: Start while active -> 24 orders of [mute(true), permission(true), foreground(false), stop]
            Family(name: "activeStart_resign_grant_stop", resignBeforeOps: false, activityBecomes: false, permissionGranted: true, haltEvent: .stop, alsoChangeSettingsOnMute: false),
            // Family 2: Start while active -> resign active -> 24 orders of [mute(true), permission(true), foreground(true), stop]
            Family(name: "inactiveWait_activate_grant_stop", resignBeforeOps: true, activityBecomes: true, permissionGranted: true, haltEvent: .stop, alsoChangeSettingsOnMute: true),
            // Family 3: Start while active -> 24 orders of [mute(true), permission(false), foreground(false), stop]
            Family(name: "activeStart_resign_deny_stop", resignBeforeOps: false, activityBecomes: false, permissionGranted: false, haltEvent: .stop, alsoChangeSettingsOnMute: true),
            // Family 4: Start while active -> resign active -> 24 orders of [mute+settings, permission(true), foreground(true), credential(nil)]
            Family(name: "inactiveWait_activate_grant_credRemoved", resignBeforeOps: true, activityBecomes: true, permissionGranted: true, haltEvent: .credential(active: nil), alsoChangeSettingsOnMute: true),
            // Family 5: Start while active -> resign active -> 24 orders of [mute+settings, permission(true), foreground(true), shutdown]
            Family(name: "inactiveWait_activate_grant_shutdown", resignBeforeOps: true, activityBecomes: true, permissionGranted: true, haltEvent: .shutdown, alsoChangeSettingsOnMute: true),
        ]

        let targetSettings = CaptureSettings(voiceProcessing: .on, bluetoothMic: true)

        for family in families {
            for (permIdx, order) in perms.enumerated() {
                var driver = MachineDriver(SenderMachine(), startMs: 1_000)
                driver.sendRaw(.foreground(true), at: 1_000)
                driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_000)
                let reqEffects = driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
                let ep = driver.machine.state.epoch
                XCTAssertEqual(reqEffects, [.requestPermission(ep)], "\(family.name)#\(permIdx)")

                if family.resignBeforeOps {
                    XCTAssertTrue(driver.sendRaw(.foreground(false), at: 1_015).isEmpty)
                }

                // Track simulated capture unit state strictly from emitted effects to prove Mute Wins
                // and exact start eligibility across every single one of the 96 sequences!
                var captureRunning = false
                var captureMuted: Bool? = nil
                var captureSettings: CaptureSettings? = nil
                var startCount = 0

                func observeEffects(_ effects: [Effect], stepLabel: String) {
                    for eff in effects {
                        switch eff {
                        case let .start(startEp, s, m):
                            XCTAssertEqual(startEp, ep, "\(family.name)#\(permIdx) \(stepLabel)")
                            startCount += 1
                            captureRunning = true
                            captureMuted = m
                            captureSettings = s
                            if driver.machine.state.muted {
                                XCTAssertTrue(m, "Mute violated at .start in \(family.name)#\(permIdx) \(stepLabel)")
                            }
                        case let .mute(muteEp, m):
                            XCTAssertEqual(muteEp, ep, "\(family.name)#\(permIdx) \(stepLabel)")
                            XCTAssertTrue(captureRunning, "Mute emitted when capture not running in \(family.name)#\(permIdx) \(stepLabel)")
                            captureMuted = m
                        case let .applySettings(setEp, s):
                            XCTAssertEqual(setEp, ep, "\(family.name)#\(permIdx) \(stepLabel)")
                            XCTAssertTrue(captureRunning, "applySettings emitted when capture not running in \(family.name)#\(permIdx) \(stepLabel)")
                            captureSettings = s
                        case let .stop(stopEp):
                            XCTAssertEqual(stopEp, ep, "\(family.name)#\(permIdx) \(stepLabel)")
                            captureRunning = false
                            captureMuted = nil
                            captureSettings = nil
                        default:
                            break
                        }
                    }
                    if captureRunning {
                        XCTAssertEqual(captureMuted, driver.machine.state.muted, "Capture mute diverged in \(family.name)#\(permIdx) \(stepLabel)")
                        if driver.machine.state.muted {
                            XCTAssertEqual(captureMuted, true, "Mute wins violated in \(family.name)#\(permIdx) \(stepLabel)")
                        }
                        XCTAssertEqual(captureSettings, driver.machine.state.captureSettings, "Capture settings diverged in \(family.name)#\(permIdx) \(stepLabel)")
                    }
                }

                var t: UInt64 = 1_020
                for op in order {
                    t += 10
                    switch op {
                    case .mute:
                        observeEffects(driver.sendRaw(.mute(true), at: t), stepLabel: "mute")
                        if family.alsoChangeSettingsOnMute {
                            t += 5
                            observeEffects(driver.sendRaw(.settings(targetSettings), at: t), stepLabel: "settings")
                        }
                    case .permission:
                        observeEffects(driver.sendRaw(.permission(ep, granted: family.permissionGranted), at: t), stepLabel: "permission")
                    case .activity:
                        observeEffects(driver.sendRaw(.foreground(family.activityBecomes), at: t), stepLabel: "activity")
                    case .halt:
                        observeEffects(driver.sendRaw(family.haltEvent, at: t), stepLabel: "halt")
                    }
                }

                // Late activation and late stale-epoch permission after halt MUST be pure no-ops!
                let lateFg = driver.sendRaw(.foreground(true), at: t + 20)
                XCTAssertTrue(lateFg.isEmpty, "\(family.name)#\(permIdx) late foreground must not start capture")
                let latePerm = driver.sendRaw(.permission(ep, granted: true), at: t + 30)
                XCTAssertTrue(latePerm.isEmpty, "\(family.name)#\(permIdx) late stale permission must be ignored")

                // Verify exact start count for this permutation!
                let permIdxInOrder = order.firstIndex(of: .permission)!
                let actIdxInOrder = order.firstIndex(of: .activity)!
                let haltIdxInOrder = order.firstIndex(of: .halt)!
                let shouldHaveStarted: Bool
                if !family.permissionGranted {
                    shouldHaveStarted = false
                } else if !family.resignBeforeOps {
                    // Started active, activity sets foreground(false): starts iff permission occurs before BOTH activity and halt!
                    shouldHaveStarted = permIdxInOrder < actIdxInOrder && permIdxInOrder < haltIdxInOrder
                } else {
                    // Resigned before ops, activity sets foreground(true): starts iff BOTH permission and activity occur before halt!
                    shouldHaveStarted = permIdxInOrder < haltIdxInOrder && actIdxInOrder < haltIdxInOrder
                }
                XCTAssertEqual(startCount, shouldHaveStarted ? 1 : 0, "Wrong startCount for \(family.name)#\(permIdx) order=\(order)")
                XCTAssertFalse(captureRunning, "Capture must be stopped at end of \(family.name)#\(permIdx)")
                XCTAssertFalse(driver.machine.state.wanted)
                if case .shutdown = family.haltEvent {
                    XCTAssertTrue(driver.machine.state.isShutdown)
                } else {
                    XCTAssertTrue(driver.machine.state.muted, "Mute must persist across halt")
                }
            }
        }
    }

    // MARK: - Immediate Halt on Authenticated bye("revoked")

    func testAuthenticatedByeRevokedHaltsImmediatelyAndClosesBothLinks() {
        // Case A: Dual links (active A + verified staged B), bye("revoked") arrives on active A.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = verifyStagedB(in: &driver, baseMs: audioAlarm.dueMs + 10)

            let revEffects = driver.sendRaw(
                .link(epoch: epoch, id: aID, .control(.bye(seq: 2, reason: "revoked"))),
                at: audioAlarm.dueMs + 100
            )
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertFalse(driver.machine.state.captureStarted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertEqual(driver.machine.state.epoch, epoch + 1)
            XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1, "Credential must be kept")
            XCTAssertTrue(driver.machine.state.message?.contains("pair again or tap Start") == true)

            // Gate closed BEFORE close for BOTH links, both links closed, capture stopped, no retry armed.
            let aGateIdx = revEffects.firstIndex(of: .link(epoch: epoch, id: aID, .gate(false)))
            let aCloseIdx = revEffects.firstIndex(of: .link(epoch: epoch, id: aID, .close))
            let bGateIdx = revEffects.firstIndex(of: .link(epoch: epoch, id: bID, .gate(false)))
            let bCloseIdx = revEffects.firstIndex(of: .link(epoch: epoch, id: bID, .close))
            let stopIdx = revEffects.firstIndex(of: .stop(epoch))
            XCTAssertNotNil(aGateIdx)
            XCTAssertNotNil(aCloseIdx)
            XCTAssertNotNil(bGateIdx)
            XCTAssertNotNil(bCloseIdx)
            XCTAssertNotNil(stopIdx)
            XCTAssertLessThan(aGateIdx!, aCloseIdx!)
            XCTAssertLessThan(bGateIdx!, bCloseIdx!)
            XCTAssertLessThan(aGateIdx!, stopIdx!)
            XCTAssertLessThan(bGateIdx!, stopIdx!)
            XCTAssertTrue(revEffects.armedAlarms(kind: .retry).isEmpty)
            // Does not echo bye back on the link that sent bye("revoked"), while sending best-effort bye("close") on sibling B.
            XCTAssertFalse(revEffects.sentControls(for: aID).contains { if case .bye = $0 { return true }; return false })
            XCTAssertTrue(revEffects.sentControls(for: bID).contains { if case .bye(_, reason: "close") = $0 { return true }; return false })
        }

        // Case B: Dual links (active A + verified staged B), bye("revoked") arrives on staged B.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = verifyStagedB(in: &driver, baseMs: audioAlarm.dueMs + 10)

            let revEffects = driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.bye(seq: 1, reason: "revoked"))),
                at: audioAlarm.dueMs + 100
            )
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1)
            XCTAssertTrue(revEffects.contains(.link(epoch: epoch, id: aID, .gate(false))))
            XCTAssertTrue(revEffects.contains(.link(epoch: epoch, id: aID, .close)))
            XCTAssertTrue(revEffects.contains(.link(epoch: epoch, id: bID, .gate(false))))
            XCTAssertTrue(revEffects.contains(.link(epoch: epoch, id: bID, .close)))
            XCTAssertTrue(revEffects.contains(.stop(epoch)))
            XCTAssertTrue(revEffects.armedAlarms(kind: .retry).isEmpty)
        }
    }

    func testStaleUnauthenticatedOrNonRevokedByeDoesNotHalt() {
        // 1. Stale seq (<= seen) is dropped without halting.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let eff = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.bye(seq: 1, reason: "revoked"))), at: 1_200)
            XCTAssertTrue(eff.isEmpty)
            XCTAssertTrue(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.state.active?.id, aID)
        }

        // 2. Stale epoch is ignored without halting.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let eff = driver.sendRaw(.link(epoch: epoch - 1, id: aID, .control(.bye(seq: 99, reason: "revoked"))), at: 1_200)
            XCTAssertTrue(eff.isEmpty)
            XCTAssertTrue(driver.machine.state.wanted)
        }

        // 3. seq == 0 is a protocol error (closes link and seeks, does NOT halt!).
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            _ = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.bye(seq: 0, reason: "revoked"))), at: 1_200)
            XCTAssertTrue(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNotNil(driver.machine.state.staged)
        }

        // 4. control-channel provenance contract violation: control BEFORE .channelOpen is dropped, never buffered,
        //    never closes the link, and never halts (even if DTLS/transport is already verified!).
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            driver.sendRaw(.foreground(true))
            driver.sendRaw(.credential(active: TestFixtures.revision1))
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
            let epoch = driver.machine.state.epoch
            driver.sendRaw(.permission(epoch, granted: true), at: 1_005)
            driver.sendRaw(.capture(epoch, .running), at: 1_010)
            let bID = driver.machine.state.staged!.id
            driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
            driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
            driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
            driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: 1_060)
            driver.sendRaw(.link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: 1_065)
            // No .channelOpen yet -> contract violation: drop silently, keep link intact, do not halt!
            let eff = driver.sendRaw(.link(epoch: epoch, id: bID, .control(.bye(seq: 1, reason: "revoked"))), at: 1_070)
            XCTAssertTrue(eff.isEmpty, "Control before .channelOpen must be dropped without side effects")
            XCTAssertTrue(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.state.staged?.id, bID)
            XCTAssertEqual(driver.machine.state.staged?.seen, 0, "Dropped pre-channelOpen control must not advance seen")
        }

        // 5. Ordinary bye("sleep") still removes link and retries rather than halting.
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            _ = driver.sendRaw(.link(epoch: epoch, id: aID, .control(.bye(seq: 2, reason: "sleep"))), at: 1_200)
            XCTAssertTrue(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNotNil(driver.machine.state.staged)
        }
    }

    // MARK: - Both Callback Orders, Contract-Violation Drop, Media Verification Independence

    func testBothCallbackOrdersForRevocationAndIndependentMediaVerification() {
        // Order A (channelOpen BEFORE any transport observation) on committed B with incumbent A active:
        // bye("revoked") MUST halt immediately, closing BOTH A (with gate(false)) and B (never ungated),
        // even though B never received .transport(dtlsConnected: true, ...)!
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = driver.machine.state.staged!.id
            let t0 = audioAlarm.dueMs + 10
            driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: t0)
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: t0 + 10)
            driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: t0 + 20)
            driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: t0 + 30)
            driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: t0 + 40)

            // .channelOpen arrives BEFORE any .transport(...) -> no gate opens, no monitoring starts!
            let openEff = driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: t0 + 50)
            XCTAssertTrue(openEff.isEmpty, "channelOpen alone must not open gate or start monitoring")
            XCTAssertFalse(driver.machine.state.staged!.dtls)
            XCTAssertFalse(driver.machine.state.staged!.isVerified)

            // Authenticated bye("revoked") arrives BEFORE positive transport -> HALTS AT ONCE!
            let revEff = driver.sendRaw(
                .link(epoch: epoch, id: bID, .control(.bye(seq: 1, reason: "revoked"))),
                at: t0 + 60
            )
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1)
            XCTAssertEqual(driver.machine.state.message, "Mac revoked pairing — pair again or tap Start to retry")
            XCTAssertTrue(revEff.contains(.link(epoch: epoch, id: aID, .gate(false))))
            XCTAssertTrue(revEff.contains(.link(epoch: epoch, id: aID, .close)))
            XCTAssertFalse(revEff.contains(.link(epoch: epoch, id: bID, .gate(true))))
            XCTAssertTrue(revEff.contains(.link(epoch: epoch, id: bID, .close)))
            XCTAssertTrue(revEff.contains(.stop(epoch)))
            XCTAssertTrue(revEff.armedAlarms(kind: .retry).isEmpty)
        }

        // Order A during .applying: channelOpen -> bye("revoked") BEFORE .applied(.success), NO transport ever!
        // Must halt at .applied(.success) WITHOUT ever opening B's gate or arming .verify, closing incumbent A too!
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = driver.machine.state.staged!.id
            let t0 = audioAlarm.dueMs + 10
            driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: t0)
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: t0 + 10)
            driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: t0 + 20)
            driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: t0 + 30)
            // In .applying: channelOpen -> bye("revoked"), ZERO transport events!
            XCTAssertTrue(driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: t0 + 35).isEmpty)
            XCTAssertTrue(driver.sendRaw(.link(epoch: epoch, id: bID, .control(.bye(seq: 1, reason: "revoked"))), at: t0 + 38).isEmpty)

            let applyEff = driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: t0 + 40)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertFalse(applyEff.contains(.link(epoch: epoch, id: bID, .gate(true))))
            XCTAssertTrue(applyEff.armedAlarms(kind: .verify).isEmpty)
            XCTAssertTrue(applyEff.contains(.link(epoch: epoch, id: aID, .gate(false))))
            XCTAssertTrue(applyEff.contains(.link(epoch: epoch, id: aID, .close)))
            XCTAssertTrue(applyEff.contains(.link(epoch: epoch, id: bID, .close)))
            XCTAssertTrue(applyEff.contains(.stop(epoch)))
            XCTAssertEqual(driver.machine.state.message, "Mac revoked pairing — pair again or tap Start to retry")
        }

        // Order B (transport first, then channelOpen, then bye("revoked")) on committed B:
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            driver.sendRaw(.foreground(true))
            driver.sendRaw(.credential(active: TestFixtures.revision1))
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
            let epoch = driver.machine.state.epoch
            driver.sendRaw(.permission(epoch, granted: true), at: 1_005)
            driver.sendRaw(.capture(epoch, .running), at: 1_010)
            let bID = driver.machine.state.staged!.id
            driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
            driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
            driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
            driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: 1_060)
            let tEff = driver.sendRaw(.link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: 1_065)
            XCTAssertTrue(tEff.contains(.link(epoch: epoch, id: bID, .gate(true))))
            _ = driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 1_070)

            let revEff = driver.sendRaw(.link(epoch: epoch, id: bID, .control(.bye(seq: 1, reason: "revoked"))), at: 1_075)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertTrue(revEff.contains(.link(epoch: epoch, id: bID, .gate(false))))
            XCTAssertTrue(revEff.contains(.link(epoch: epoch, id: bID, .close)))
            XCTAssertTrue(revEff.contains(.stop(epoch)))
            XCTAssertEqual(driver.machine.state.message, "Mac revoked pairing — pair again or tap Start to retry")
        }

        // Media verification stays independent: channelOpen + valid health(ack: 0) before positive transport
        // NEVER opens gate or starts monitoring; gate opens ONLY once positive verified transport arrives!
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            driver.sendRaw(.foreground(true))
            driver.sendRaw(.credential(active: TestFixtures.revision1))
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
            let epoch = driver.machine.state.epoch
            driver.sendRaw(.permission(epoch, granted: true), at: 1_005)
            driver.sendRaw(.capture(epoch, .running), at: 1_010)
            let bID = driver.machine.state.staged!.id
            driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 1_030)
            driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
            driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
            driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: 1_060)

            let openEff = driver.sendRaw(.link(epoch: epoch, id: bID, .channelOpen), at: 1_065)
            XCTAssertTrue(openEff.isEmpty)
            let earlyHealthEff = driver.sendRaw(.link(epoch: epoch, id: bID, .control(.health(seq: 1, ack: 0, rx: 0, selected: false, output: true))), at: 1_070)
            XCTAssertTrue(earlyHealthEff.isEmpty, "No gate or monitoring may open before positive media verification")
            XCTAssertEqual(driver.machine.state.staged?.seen, 1)

            // Positive transport verification arrives -> NOW gate opens and monitoring begins!
            let verEff = driver.sendRaw(.link(epoch: epoch, id: bID, .transport(iceConnected: true, dtlsConnected: true, selected: TestFixtures.boundary)), at: 1_080)
            XCTAssertTrue(verEff.contains(.link(epoch: epoch, id: bID, .gate(true))))
            XCTAssertTrue(driver.machine.state.staged!.monitoring)
            XCTAssertFalse(verEff.sentControls(for: bID).isEmpty)
        }
    }

    func testRefusalStreakWithNoVerifiedLinkNeverOpensGateOrSendsAudio() {
        var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)

        // Drop verification on A (simulating peer disconnection/path loss while bye was lost) and let audio watchdog expire.
        let gateOff = driver.sendRaw(
            .link(epoch: epoch, id: aID, .transport(iceConnected: false, dtlsConnected: false, selected: nil)),
            at: 1_200
        )
        XCTAssertTrue(gateOff.contains(.link(epoch: epoch, id: aID, .gate(false))))
        XCTAssertFalse(driver.machine.isSending(at: 1_200))

        let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
        driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
        XCTAssertNotNil(driver.machine.state.staged)

        // Refusal streak over >= 15 s while A remains unverified: ZERO .gate(true), isSending == false every step!
        var t = audioAlarm.dueMs + 100
        for attempt in 1...4 {
            let bID = driver.machine.state.staged!.id
            let refEffects = driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.failure(.notRecognised))), at: t)
            XCTAssertFalse(
                refEffects.contains { if case .link(_, _, .gate(true)) = $0 { return true }; return false },
                "Attempt \(attempt): gate must never open during unverified refusal streak"
            )
            XCTAssertFalse(driver.machine.isSending(at: t))
            if driver.machine.state.wanted {
                let retryAlarm = refEffects.armedAlarms(kind: .retry).first!
                XCTAssertEqual(retryAlarm.dueMs, t + Timing.senderAdvisoryRetryDelayMs)
                t = retryAlarm.dueMs + 100
                let seekEffects = driver.sendRaw(.fired(epoch: epoch, retryAlarm), at: t)
                XCTAssertFalse(seekEffects.contains { if case .link(_, _, .gate(true)) = $0 { return true }; return false })
                XCTAssertFalse(driver.machine.isSending(at: t))
                t += 100
            }
        }

        XCTAssertFalse(driver.machine.state.wanted, "15 s refusal streak must halt")
        XCTAssertEqual(driver.machine.state.message, "Pair again or tap Start to retry")
        XCTAssertEqual(driver.machine.state.revision, TestFixtures.revision1, "Credential must be kept")
    }

    // MARK: - Link-scoped recheckBoundary after pathChanged (surviving created links only)

    func testSenderPathChangedEmitsRecheckBoundaryOnlyForSurvivingCreatedLinks() {
        // 1. Stopped sender: zero recheckBoundary.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            XCTAssertTrue(driver.sendRaw(.pathChanged, at: 1_010).isEmpty)
        }

        // 2. Active A alone -> gate(false) BEFORE recheckBoundary(A).
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let eff = driver.sendRaw(.pathChanged, at: 1_200)
            let gateIdx = eff.firstIndex(of: .link(epoch: epoch, id: aID, .gate(false)))
            let recheckIdx = eff.firstIndex(of: .link(epoch: epoch, id: aID, .recheckBoundary))
            XCTAssertNotNil(gateIdx)
            XCTAssertNotNil(recheckIdx)
            XCTAssertLessThan(gateIdx!, recheckIdx!)
        }

        // 3. Active A + staged B in .opening -> ONLY A gets recheckBoundary (B has no peer yet!).
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = driver.machine.state.staged!.id
            XCTAssertEqual(driver.machine.state.staged?.phase, .opening)

            let eff = driver.sendRaw(.pathChanged, at: audioAlarm.dueMs + 10)
            XCTAssertEqual(eff.linkEffects().filter { $0.effect == .recheckBoundary }.map(\.id), [aID])

            // Advance B into .creating -> still not created -> ONLY A gets recheckBoundary!
            driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: audioAlarm.dueMs + 20)
            XCTAssertEqual(driver.machine.state.staged?.phase, .creating)
            let effCreating = driver.sendRaw(.pathChanged, at: audioAlarm.dueMs + 25)
            XCTAssertEqual(effCreating.linkEffects().filter { $0.effect == .recheckBoundary }.map(\.id), [aID])

            // Advance B past .created(.success) into .preparing -> BOTH A and B get recheckBoundary!
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: audioAlarm.dueMs + 30)
            XCTAssertEqual(driver.machine.state.staged?.phase, .preparing)
            let effPreparing = driver.sendRaw(.pathChanged, at: audioAlarm.dueMs + 35)
            XCTAssertEqual(effPreparing.linkEffects().filter { $0.effect == .recheckBoundary }.map(\.id), [aID, bID])
        }

        // 4. Ordinary retry expedited on pathChanged -> newly allocated staged B is in .opening, ZERO recheckBoundary!
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 0)
            driver.sendRaw(.foreground(true))
            driver.sendRaw(.credential(active: TestFixtures.revision1))
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
            let epoch = driver.machine.state.epoch
            driver.sendRaw(.permission(epoch, granted: true), at: 5)
            driver.sendRaw(.capture(epoch, .running), at: 10)
            let b1 = driver.machine.state.staged!.id
            driver.sendRaw(.link(epoch: epoch, id: b1, .opened(.failure(.timeout))), at: 50)
            XCTAssertNil(driver.machine.state.staged)

            let eff = driver.sendRaw(.pathChanged, at: 100)
            XCTAssertNotNil(driver.machine.state.staged)
            XCTAssertTrue(eff.linkEffects().filter { $0.effect == .recheckBoundary }.isEmpty)
        }
    }

    // MARK: - Terminal shutdown state & exact-once release multiset on SenderMachine

    func testSenderShutdownReleasesAllResourcesOnceAndIgnoresAllLaterEvents() {
        // Case A: Dual-link connected Sender shuts down -> exact-once release multiset + exact effect order!
        do {
            var (driver, epoch, aID) = makeConnectedSender(startMs: 1_000)
            let audioAlarm = driver.machine.state.alarm(kind: .audio, link: aID)!
            driver.sendRaw(.fired(epoch: epoch, audioAlarm), at: audioAlarm.dueMs)
            let bID = verifyStagedB(in: &driver, baseMs: audioAlarm.dueMs + 10)
            let preAlarms = driver.machine.state.alarms

            let shutEffects = driver.sendRaw(.shutdown, at: audioAlarm.dueMs + 100)
            XCTAssertTrue(driver.machine.state.isShutdown)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertFalse(driver.machine.state.captureStarted)
            XCTAssertNil(driver.machine.state.active)
            XCTAssertNil(driver.machine.state.staged)
            XCTAssertTrue(driver.machine.state.alarms.isEmpty)
            XCTAssertEqual(driver.machine.state.epoch, epoch + 1)

            // Exact-once counts (no duplicate stops, gates, byes, closes, or alarm cancels).
            XCTAssertEqual(shutEffects.filter { $0 == .stop(epoch) }.count, 1)
            XCTAssertEqual(shutEffects.filter { $0 == .link(epoch: epoch, id: aID, .gate(false)) }.count, 1)
            XCTAssertEqual(shutEffects.filter { $0 == .link(epoch: epoch, id: aID, .close) }.count, 1)
            XCTAssertEqual(shutEffects.filter { $0 == .link(epoch: epoch, id: bID, .gate(false)) }.count, 1)
            XCTAssertEqual(shutEffects.filter { $0 == .link(epoch: epoch, id: bID, .close) }.count, 1)
            XCTAssertEqual(shutEffects.sentControls(for: aID).filter { if case .bye(_, reason: "stop") = $0 { return true }; return false }.count, 1)
            XCTAssertEqual(shutEffects.sentControls(for: bID).filter { if case .bye(_, reason: "stop") = $0 { return true }; return false }.count, 1)
            let cancelled = shutEffects.compactMap { eff -> Alarm? in
                if case let .cancel(ep, al) = eff, ep == epoch { return al }
                return nil
            }
            XCTAssertEqual(cancelled.count, preAlarms.count, "Every pre-shutdown alarm cancelled exactly once")
            XCTAssertEqual(Set(cancelled), preAlarms)
            // Exact total effect count: preAlarms cancels + 2 byes + 2 gate(false) + 2 close + 1 stop.
            XCTAssertEqual(shutEffects.count, preAlarms.count + 7)
            // Exact ordering: A closed completely before B, both closed before .stop(epoch).
            let aCloseIdx = shutEffects.firstIndex(of: .link(epoch: epoch, id: aID, .close))!
            let bGateIdx = shutEffects.firstIndex(of: .link(epoch: epoch, id: bID, .gate(false)))!
            let bCloseIdx = shutEffects.firstIndex(of: .link(epoch: epoch, id: bID, .close))!
            let stopIdx = shutEffects.firstIndex(of: .stop(epoch))!
            XCTAssertLessThan(aCloseIdx, bGateIdx)
            XCTAssertLessThan(bGateIdx, bCloseIdx)
            XCTAssertLessThan(bCloseIdx, stopIdx)

            let frozenState = driver.machine.state

            // Repeated shutdown and every later event are completely ignored with zero effects and zero state mutation!
            let laterEvents: [Event] = [
                .shutdown,
                .foreground(true),
                .foreground(false),
                .credential(active: TestFixtures.revision2),
                .start(TestFixtures.peerID, revision: TestFixtures.revision1),
                .stop,
                .mute(true),
                .settings(CaptureSettings(voiceProcessing: .on, bluetoothMic: true)),
                .permission(epoch, granted: true),
                .permission(epoch + 1, granted: true),
                .capture(epoch, .running),
                .startFailed(epoch, CaptureFailure(category: .startFailed)),
                .pathChanged,
                .storeFailed("late err"),
                .link(epoch: epoch, id: aID, .closed(.timeout)),
                .fired(epoch: epoch, audioAlarm),
            ]
            for (idx, ev) in laterEvents.enumerated() {
                let eff = driver.sendRaw(ev, at: audioAlarm.dueMs + 200 + UInt64(idx) * 10)
                XCTAssertTrue(eff.isEmpty, "Post-shutdown event \(ev) must produce zero effects")
                XCTAssertEqual(driver.machine.state, frozenState, "Post-shutdown event \(ev) must not mutate state")
            }
        }

        // Case B: Shutdown while permission pending -> exact effects [.stop(ep)] once.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
            let ep = driver.machine.state.epoch

            let shutEff = step(.shutdown, at: 1_020)
            XCTAssertEqual(shutEff, [.stop(ep)])
            XCTAssertTrue(driver.machine.state.isShutdown)
            XCTAssertEqual(driver.machine.state.permission, .undetermined)
            XCTAssertTrue(step(.permission(ep, granted: true), at: 1_030).isEmpty)
            XCTAssertTrue(step(.shutdown, at: 1_040).isEmpty)
        }

        // Case C: Shutdown while opening TCP, creating RTC, and applying Answer -> exact multiset for each!
        for targetPhase in ["opening", "creating", "applying"] {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            _ = step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
            let ep = driver.machine.state.epoch
            _ = step(.permission(ep, granted: true), at: 1_015)
            _ = step(.capture(ep, .running), at: 1_020)
            let bID = driver.machine.state.staged!.id
            if targetPhase == "creating" || targetPhase == "applying" {
                _ = step(.link(epoch: ep, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_030)
            }
            if targetPhase == "applying" {
                _ = step(.link(epoch: ep, id: bID, .created(.success(()))), at: 1_040)
                _ = step(.link(epoch: ep, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_050)
                _ = step(.link(epoch: ep, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_060)
                _ = step(.link(epoch: ep, id: bID, .channelOpen), at: 1_065)
                _ = step(.link(epoch: ep, id: bID, .control(.health(seq: 1, ack: 0, rx: 0, selected: false, output: false))), at: 1_066)
            }
            let expectedAlarm = driver.machine.state.alarms.first!
            XCTAssertEqual(driver.machine.state.alarms.count, 1)

            let shutEff = step(.shutdown, at: 1_070)
            XCTAssertEqual(
                shutEff,
                [
                    .cancel(epoch: ep, expectedAlarm),
                    .link(epoch: ep, id: bID, .close),
                    .stop(ep),
                ],
                "Exact release multiset & order mismatch for shutdown in phase '\(targetPhase)'"
            )
            XCTAssertTrue(driver.machine.state.isShutdown)
            XCTAssertTrue(step(.shutdown, at: 1_080).isEmpty)
        }

        // Case D: Shutdown while already stopped emits nothing and ignores later starts.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            var checker = SenderInvariantChecker()
            func step(_ ev: Event, at t: UInt64) -> [Effect] {
                let eff = driver.sendRaw(ev, at: t)
                XCTAssertNil(checker.check(event: ev, nowMs: t, after: driver.machine, effects: eff))
                return eff
            }
            _ = step(.foreground(true), at: 1_000)
            _ = step(.credential(active: TestFixtures.revision1), at: 1_000)
            XCTAssertTrue(step(.shutdown, at: 1_010).isEmpty)
            XCTAssertTrue(driver.machine.state.isShutdown)
            XCTAssertTrue(step(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_020).isEmpty)
        }
    }

    // MARK: - No user-facing message contains "ICE"

    func testNoUserTextContainsICE() {
        var collectedMessages: [String] = []

        func collect(_ effects: [Effect], _ message: String?) {
            for eff in effects {
                if case let .notify(msg) = eff {
                    collectedMessages.append(msg)
                }
            }
            if let message {
                collectedMessages.append(message)
            }
        }

        // Verify timeout without connectivity (the former "without ICE" user text).
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 0)
            driver.sendRaw(.foreground(true))
            driver.sendRaw(.credential(active: TestFixtures.revision1))
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
            let epoch = driver.machine.state.epoch
            driver.sendRaw(.permission(epoch, granted: true), at: 5)
            driver.sendRaw(.capture(epoch, .running), at: 10)
            let bID = driver.machine.state.staged!.id
            driver.sendRaw(.link(epoch: epoch, id: bID, .opened(.success(TestFixtures.boundary))), at: 20)
            driver.sendRaw(.link(epoch: epoch, id: bID, .created(.success(()))), at: 30)
            driver.sendRaw(.link(epoch: epoch, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 40)
            driver.sendRaw(.link(epoch: epoch, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 50)
            let appliedEff = driver.sendRaw(.link(epoch: epoch, id: bID, .applied(.success(()))), at: 60)
            let verifyAlarm = appliedEff.armedAlarms(kind: .verify).first!
            let timeoutEff = driver.sendRaw(.fired(epoch: epoch, verifyAlarm), at: verifyAlarm.dueMs)
            collect(timeoutEff, driver.machine.state.message)
            XCTAssertEqual(driver.machine.state.message, "Connection timed out — UDP may be restricted")
        }

        // All SignalFailure display messages, capture halt messages, and prerequisite/revocation messages.
        let allFailures: [SignalFailure] = [
            .plainBusy, .plainVersion, .notRecognised, .badTag, .malformed, .timeout,
            .busy, .noCandidate, .unavailable, .cancelled, .internalError, .boundaryViolation,
        ]
        for failure in allFailures {
            var driver = MachineDriver(SenderMachine(), startMs: 0)
            driver.sendRaw(.foreground(true))
            driver.sendRaw(.credential(active: TestFixtures.revision1))
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
            let ep = driver.machine.state.epoch
            driver.sendRaw(.permission(ep, granted: true), at: 5)
            driver.sendRaw(.capture(ep, .running), at: 10)
            let bID = driver.machine.state.staged!.id
            let eff = driver.sendRaw(.link(epoch: ep, id: bID, .opened(.failure(failure))), at: 20)
            collect(eff, driver.machine.state.message)
        }

        for cap in [CaptureState.permissionDenied, .needsUserStart, .hardwareFailure("hw"), .off] {
            collectedMessages.append(cap.haltReason)
        }

        XCTAssertFalse(collectedMessages.isEmpty)
        for msg in collectedMessages {
            XCTAssertFalse(
                msg.range(of: #"\bICE\b"#, options: [.regularExpression, .caseInsensitive]) != nil,
                "User text must not contain ICE: \(msg)"
            )
        }
    }

    // MARK: - Structured SenderTerminalReason (No App Text Matching)

    func testSenderTerminalReasonCoversEveryHaltPathAndClearsOnNewStart() {
        func startRunning(
            in driver: inout MachineDriver<SenderMachine>,
            at t0: UInt64,
            revision: UUID = TestFixtures.revision1
        ) -> UInt64 {
            driver.sendRaw(.foreground(true), at: t0)
            driver.sendRaw(.credential(active: revision), at: t0)
            driver.sendRaw(.start(TestFixtures.peerID, revision: revision), at: t0 + 1)
            let ep = driver.machine.state.epoch
            XCTAssertNil(driver.machine.terminalReason, "Accepted .start must clear terminalReason")
            driver.sendRaw(.permission(ep, granted: true), at: t0 + 2)
            driver.sendRaw(.capture(ep, .running), at: t0 + 3)
            XCTAssertNil(driver.machine.terminalReason)
            return ep
        }

        // 1. Initial nil, rejected .start keeps nil, explicit .stop -> .userStopped, new .start clears to nil.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            XCTAssertNil(driver.machine.terminalReason)
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_000)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.terminalReason, "Rejected start must not fabricate a terminalReason")

            _ = startRunning(in: &driver, at: 1_010)
            driver.sendRaw(.stop, at: 1_020)
            XCTAssertEqual(driver.machine.terminalReason, .userStopped)

            _ = startRunning(in: &driver, at: 1_030)
            XCTAssertNil(driver.machine.terminalReason)
        }

        // 2. Permission denied directly via Event.permission(granted: false) -> .permissionDenied (no capture event).
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            driver.sendRaw(.foreground(true), at: 1_000)
            driver.sendRaw(.credential(active: TestFixtures.revision1), at: 1_000)
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: 1_010)
            let ep = driver.machine.state.epoch
            driver.sendRaw(.permission(ep, granted: false), at: 1_020)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.terminalReason, .permissionDenied)
        }

        // 3. Permission denied via Event.capture(.permissionDenied) -> .permissionDenied.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            let ep = startRunning(in: &driver, at: 1_000)
            driver.sendRaw(.capture(ep, .permissionDenied), at: 1_050)
            XCTAssertEqual(driver.machine.terminalReason, .permissionDenied)
        }

        // 4. Direct bye("revoked") -> .revokedByMac (distinct from .repeatedlyRefused).
        do {
            var (driver, ep, aID) = makeConnectedSender(startMs: 1_000)
            XCTAssertNil(driver.machine.terminalReason)
            let seq = (driver.machine.state.active?.seen ?? 0) + 1
            driver.sendRaw(.link(epoch: ep, id: aID, .control(.bye(seq: seq, reason: "revoked"))), at: 1_200)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.terminalReason, .revokedByMac)
        }

        // 5. Buffered bye("revoked") during .applying (terminal event is .applied(.success)) -> .revokedByMac!
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            let ep = startRunning(in: &driver, at: 1_000)
            let bID = driver.machine.state.staged!.id
            driver.sendRaw(.link(epoch: ep, id: bID, .opened(.success(TestFixtures.boundary))), at: 1_020)
            driver.sendRaw(.link(epoch: ep, id: bID, .created(.success(()))), at: 1_030)
            driver.sendRaw(.link(epoch: ep, id: bID, .prepared(.success(TestFixtures.offerSDP))), at: 1_040)
            driver.sendRaw(.link(epoch: ep, id: bID, .negotiated(.success(TestFixtures.answerSDP))), at: 1_050)
            driver.sendRaw(.link(epoch: ep, id: bID, .channelOpen), at: 1_055)
            driver.sendRaw(.link(epoch: ep, id: bID, .control(.bye(seq: 1, reason: "revoked"))), at: 1_058)
            XCTAssertTrue(driver.machine.state.wanted)
            XCTAssertNil(driver.machine.terminalReason)

            driver.sendRaw(.link(epoch: ep, id: bID, .applied(.success(()))), at: 1_060)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.terminalReason, .revokedByMac)
        }

        // 6. Repeated notRecognised (>= 3 spanning >= 15 s) -> .repeatedlyRefused.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 0)
            let ep = startRunning(in: &driver, at: 0)
            var t: UInt64 = 100
            for _ in 0..<4 {
                guard driver.machine.state.wanted, let bID = driver.machine.state.staged?.id else { break }
                let eff = driver.sendRaw(.link(epoch: ep, id: bID, .opened(.failure(.notRecognised))), at: t)
                if let retry = eff.armedAlarms(kind: .retry).first {
                    t = retry.dueMs + 10
                    driver.sendRaw(.fired(epoch: ep, retry), at: t)
                    t += 50
                }
            }
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.terminalReason, .repeatedlyRefused)
        }

        // 7. Credential removed -> .credentialRemoved; credential replaced -> .credentialChanged.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            _ = startRunning(in: &driver, at: 1_000, revision: TestFixtures.revision1)
            driver.sendRaw(.credential(active: nil), at: 1_050)
            XCTAssertEqual(driver.machine.terminalReason, .credentialRemoved)

            _ = startRunning(in: &driver, at: 1_100, revision: TestFixtures.revision1)
            driver.sendRaw(.credential(active: TestFixtures.revision2), at: 1_150)
            XCTAssertEqual(driver.machine.terminalReason, .credentialChanged)
        }

        // 8. Capture terminal states & startFailed & local boundary violation -> exact values.
        do {
            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            let ep1 = startRunning(in: &driver, at: 1_000)
            driver.sendRaw(.capture(ep1, .needsUserStart), at: 1_050)
            XCTAssertEqual(driver.machine.terminalReason, .needsUserStart)

            let ep2 = startRunning(in: &driver, at: 1_100)
            let hwErr = CaptureFailure(
                category: .audioUnitFailed,
                detail: CaptureErrorDetail(domain: .osStatus, code: -10863)
            )
            driver.sendRaw(.capture(ep2, .hardwareFailure(hwErr)), at: 1_150)
            XCTAssertEqual(driver.machine.terminalReason, .failure(.hardwareFailure(hwErr)))

            let ep3 = startRunning(in: &driver, at: 1_200)
            driver.sendRaw(.capture(ep3, .off), at: 1_250)
            XCTAssertEqual(driver.machine.terminalReason, .failure(.captureStoppedUnexpectedly))

            let ep4 = startRunning(in: &driver, at: 1_300)
            let busyErr = CaptureFailure(
                category: .sessionBusy,
                detail: CaptureErrorDetail(domain: .osStatus, code: 560_030_580)
            )
            driver.sendRaw(.startFailed(ep4, busyErr), at: 1_350)
            XCTAssertEqual(driver.machine.terminalReason, .failure(.captureStartFailed(busyErr)))

            var (connected, ep5, aID) = makeConnectedSender(startMs: 2_000)
            let badLocal = LinkBoundary(local: "192.168.1.9", remote: TestFixtures.boundary.remoteAddress, index: 1)
            connected.sendRaw(.link(epoch: ep5, id: aID, .transport(iceConnected: true, dtlsConnected: true, selected: badLocal)), at: 2_200)
            XCTAssertEqual(connected.machine.terminalReason, .failure(.localBoundaryViolation))
        }

        // 9. Shutdown while wanted -> .userStopped; shutdown while stopped preserves prior terminalReason.
        do {
            var (connected, _, _) = makeConnectedSender(startMs: 1_000)
            connected.sendRaw(.shutdown, at: 1_200)
            XCTAssertEqual(connected.machine.terminalReason, .userStopped)

            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            let ep = startRunning(in: &driver, at: 1_000)
            driver.sendRaw(.capture(ep, .needsUserStart), at: 1_050)
            XCTAssertEqual(driver.machine.terminalReason, .needsUserStart)
            driver.sendRaw(.shutdown, at: 1_060)
            XCTAssertEqual(driver.machine.terminalReason, .needsUserStart)
            driver.sendRaw(.stop, at: 1_070)
            XCTAssertEqual(driver.machine.terminalReason, .needsUserStart)
        }
    }

    // MARK: - Sanitized Failure Categories & Planted Address/Secret Redaction

    func testFailureCategoriesStripPlantedAddressesAndSecretsAcrossAllOutputs() {
        let plantedAddress = "100.64.23.45"
        let plantedPeerIP = "100.100.77.88"
        let plantedSecret = "SECRET-PAIRING-KEY-9F3A7B"
        let plantedCode = "CODE-ABCD-EFGH-IJKL"
        let plantedUnallowlistedCode = 987_654
        let forbiddenSentinels = [
            plantedAddress,
            plantedPeerIP,
            plantedSecret,
            plantedCode,
            String(plantedUnallowlistedCode),
        ]

        func assertNoSentinelsLeak(
            in texts: [String],
            context: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            for text in texts {
                for sentinel in forbiddenSentinels {
                    XCTAssertFalse(
                        text.contains(sentinel),
                        "Planted sentinel '\(sentinel)' leaked in \(context): \(text)",
                        file: file,
                        line: line
                    )
                }
            }
        }

        func collectOutputs(
            machine: SenderMachine,
            effects: [Effect],
            recordedDiagnostics: inout [String]
        ) -> [String] {
            var texts: [String] = []
            if let reason = machine.terminalReason {
                let diag = reason.diagnosticSummary
                recordedDiagnostics.append("terminal:\(diag)")
                texts.append(diag)
                texts.append(String(describing: reason))
                texts.append(String(reflecting: reason))
            }
            if let msg = machine.state.message {
                texts.append(msg)
            }
            texts.append(String(describing: machine.state.capture))
            texts.append(String(reflecting: machine.state.capture))
            texts.append(CaptureDiagnosticsSnapshot.stateDescription(machine.state.capture, muted: machine.state.muted))
            for eff in effects {
                if case let .notify(notifyText) = eff {
                    // Simulate integration runner recording `.notify` verbatim.
                    recordedDiagnostics.append("notify:\(notifyText)")
                    texts.append(notifyText)
                }
            }
            texts.append(contentsOf: recordedDiagnostics)
            return texts
        }

        func startWaitingForCapture(in driver: inout MachineDriver<SenderMachine>, at t0: UInt64) -> UInt64 {
            driver.sendRaw(.foreground(true), at: t0)
            driver.sendRaw(.credential(active: TestFixtures.revision1), at: t0)
            driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: t0 + 1)
            let ep = driver.machine.state.epoch
            driver.sendRaw(.permission(ep, granted: true), at: t0 + 2)
            return ep
        }

        // Case 1: Allowlisted domain (NSOSStatusErrorDomain) with planted addresses & secrets in userInfo/description.
        do {
            let poisonedOSStatus = NSError(
                domain: NSOSStatusErrorDomain,
                code: -10863,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed on \(plantedAddress) key=\(plantedSecret)",
                    NSLocalizedFailureReasonErrorKey: "Peer \(plantedPeerIP) code=\(plantedCode)",
                    NSLocalizedRecoverySuggestionErrorKey: "Retry \(plantedAddress)",
                ]
            )
            let failure = CaptureFailure.from(error: poisonedOSStatus, defaultCategory: .startFailed)
            XCTAssertEqual(failure.category, .audioUnitFailed)
            XCTAssertEqual(failure.detail, CaptureErrorDetail(domain: .osStatus, code: -10863))
            XCTAssertEqual(failure.displayText, CaptureFailureCategory.audioUnitFailed.displayText)
            XCTAssertEqual(failure.diagnosticSummary, "audio_unit_failed (OSStatus:-10863)")

            var driver = MachineDriver(SenderMachine(), startMs: 1_000)
            let ep = startWaitingForCapture(in: &driver, at: 1_000)
            let effects = driver.sendRaw(.startFailed(ep, failure), at: 1_020)

            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.terminalReason, .failure(.captureStartFailed(failure)))
            XCTAssertEqual(driver.machine.state.message, CaptureFailureCategory.audioUnitFailed.displayText)
            XCTAssertTrue(effects.contains(.notify(CaptureFailureCategory.audioUnitFailed.displayText)))

            var diagLog: [String] = []
            let outputs = collectOutputs(machine: driver.machine, effects: effects, recordedDiagnostics: &diagLog)
            assertNoSentinelsLeak(in: outputs, context: "allowlisted NSOSStatus startFailed")
        }

        // Case 2: Non-allowlisted domain containing planted address, secret, AND secret numeric code.
        do {
            let untrustedError = NSError(
                domain: "com.miclink.untrusted.\(plantedAddress).\(plantedSecret)",
                code: plantedUnallowlistedCode,
                userInfo: [
                    NSLocalizedDescriptionKey: "Secret \(plantedCode) from \(plantedPeerIP)",
                ]
            )
            let failure = CaptureFailure.from(error: untrustedError, defaultCategory: .startFailed)
            XCTAssertEqual(failure.category, .startFailed)
            XCTAssertNil(failure.detail, "Non-allowlisted domain and its numeric code must both be dropped")
            XCTAssertEqual(failure.displayText, CaptureFailureCategory.startFailed.displayText)
            XCTAssertEqual(failure.diagnosticSummary, "start_failed")

            var driver = MachineDriver(SenderMachine(), startMs: 2_000)
            let ep = startWaitingForCapture(in: &driver, at: 2_000)
            let effects = driver.sendRaw(.startFailed(ep, failure), at: 2_020)

            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.terminalReason, .failure(.captureStartFailed(failure)))
            var diagLog: [String] = []
            let outputs = collectOutputs(machine: driver.machine, effects: effects, recordedDiagnostics: &diagLog)
            assertNoSentinelsLeak(in: outputs, context: "non-allowlisted domain startFailed")
        }

        // Case 3: Non-allowlisted outer domain wrapping allowlisted underlying AVFoundationErrorDomain with poisoned description.
        do {
            let underlying = NSError(
                domain: "AVFoundationErrorDomain",
                code: -11800,
                userInfo: [NSLocalizedDescriptionKey: "Underlying \(plantedAddress) \(plantedSecret)"]
            )
            let outer = NSError(
                domain: "com.evil.\(plantedPeerIP)",
                code: plantedUnallowlistedCode,
                userInfo: [
                    NSLocalizedDescriptionKey: "Outer \(plantedCode)",
                    NSUnderlyingErrorKey: underlying,
                ]
            )
            let failure = CaptureFailure.from(error: outer, defaultCategory: .hardwareError)
            XCTAssertEqual(failure.category, .hardwareError)
            XCTAssertEqual(failure.detail, CaptureErrorDetail(domain: .avFoundation, code: -11800))
            XCTAssertEqual(failure.diagnosticSummary, "hardware_error (AVFoundation:-11800)")

            var driver = MachineDriver(SenderMachine(), startMs: 3_000)
            let ep = startWaitingForCapture(in: &driver, at: 3_000)
            driver.sendRaw(.capture(ep, .running), at: 3_010)
            let effects = driver.sendRaw(.capture(ep, .hardwareFailure(failure)), at: 3_020)

            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(driver.machine.terminalReason, .failure(.hardwareFailure(failure)))
            XCTAssertEqual(driver.machine.state.message, CaptureFailureCategory.hardwareError.displayText)
            XCTAssertTrue(effects.contains(.notify(CaptureFailureCategory.hardwareError.displayText)))
            var diagLog: [String] = []
            let outputs = collectOutputs(machine: driver.machine, effects: effects, recordedDiagnostics: &diagLog)
            assertNoSentinelsLeak(in: outputs, context: "hardwareFailure with underlying allowlisted domain")
        }

        // Case 4: Raw CaptureState.hardwareFailure / interrupted / microphoneCoveredOrMuted containing
        // planted addresses and secrets passed through CaptureEvent(sanitizing:) and stateDescription.
        do {
            let poisonedRaw = "Failed at \(plantedAddress) peer \(plantedPeerIP) key=\(plantedSecret) code=\(plantedCode) (OSStatus \(plantedUnallowlistedCode))"
            let rawHW = CaptureState.hardwareFailure(poisonedRaw)
            let sanitizedEvent = CaptureEvent(sanitizing: rawHW)
            XCTAssertEqual(sanitizedEvent, .hardwareFailure(CaptureFailure(category: .hardwareError)))

            // Direct CaptureState helpers must also never echo arbitrary hardwareFailure strings.
            assertNoSentinelsLeak(
                in: [
                    rawHW.haltReason,
                    CaptureDiagnosticsSnapshot.stateDescription(rawHW, muted: false),
                ],
                context: "CaptureState.hardwareFailure helpers"
            )

            var driver = MachineDriver(SenderMachine(), startMs: 4_000)
            let ep = startWaitingForCapture(in: &driver, at: 4_000)
            driver.sendRaw(.capture(ep, .running), at: 4_010)
            driver.sendRaw(.capture(ep, CaptureEvent(sanitizing: .interrupted(poisonedRaw))), at: 4_012)
            assertNoSentinelsLeak(
                in: [
                    String(describing: driver.machine.state.capture),
                    CaptureDiagnosticsSnapshot.stateDescription(driver.machine.state.capture, muted: false),
                ],
                context: "sanitized interrupted capture event"
            )
            driver.sendRaw(.capture(ep, CaptureEvent(sanitizing: .microphoneCoveredOrMuted(poisonedRaw))), at: 4_014)
            assertNoSentinelsLeak(
                in: [
                    String(describing: driver.machine.state.capture),
                    CaptureDiagnosticsSnapshot.stateDescription(driver.machine.state.capture, muted: false),
                ],
                context: "sanitized microphoneCoveredOrMuted capture event"
            )

            let effects = driver.sendRaw(.capture(ep, sanitizedEvent), at: 4_020)
            XCTAssertFalse(driver.machine.state.wanted)
            XCTAssertEqual(
                driver.machine.terminalReason,
                .failure(.hardwareFailure(CaptureFailure(category: .hardwareError)))
            )
            XCTAssertEqual(driver.machine.state.message, CaptureFailureCategory.hardwareError.displayText)
            XCTAssertTrue(effects.contains(.notify(CaptureFailureCategory.hardwareError.displayText)))
            var diagLog: [String] = []
            let outputs = collectOutputs(machine: driver.machine, effects: effects, recordedDiagnostics: &diagLog)
            assertNoSentinelsLeak(in: outputs, context: "sanitized CaptureState.hardwareFailure event")
        }

        // Case 5: Known AVAudioSession OSStatus codes classify into finite categories with fixed texts.
        do {
            let busyErr = NSError(
                domain: NSOSStatusErrorDomain,
                code: 560_030_580,
                userInfo: [NSLocalizedDescriptionKey: "Busy \(plantedAddress) \(plantedSecret)"]
            )
            let bgErr = NSError(
                domain: NSOSStatusErrorDomain,
                code: 561_145_187,
                userInfo: [NSLocalizedDescriptionKey: "Refused \(plantedPeerIP) \(plantedCode)"]
            )
            let busyFailure = CaptureFailure.from(error: busyErr)
            let bgFailure = CaptureFailure.from(error: bgErr)
            XCTAssertEqual(busyFailure.category, .sessionBusy)
            XCTAssertEqual(busyFailure.detail, CaptureErrorDetail(domain: .osStatus, code: 560_030_580))
            XCTAssertEqual(bgFailure.category, .backgroundRefused)
            XCTAssertEqual(bgFailure.detail, CaptureErrorDetail(domain: .osStatus, code: 561_145_187))
            assertNoSentinelsLeak(
                in: [
                    busyFailure.displayText, busyFailure.diagnosticSummary,
                    bgFailure.displayText, bgFailure.diagnosticSummary,
                ],
                context: "AVAudioSession OSStatus classification"
            )
        }
    }

    func testPreservesRefusalAttemptIDsAndTimestampsThroughRepeatedlyRefusedHalt() {
        var driver = MachineDriver(SenderMachine(), startMs: 0)
        driver.sendRaw(.foreground(true))
        driver.sendRaw(.credential(active: TestFixtures.revision1))
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1))
        let ep = driver.machine.state.epoch
        driver.sendRaw(.permission(ep, granted: true), at: 0)
        driver.sendRaw(.capture(ep, .running), at: 0)

        var recordedAttempts: [UUID: UInt64] = [:]
        var t: UInt64 = 1_000
        for _ in 0..<4 {
            guard driver.machine.state.wanted, let bID = driver.machine.state.staged?.id else { break }
            recordedAttempts[bID] = t
            let eff = driver.sendRaw(.link(epoch: ep, id: bID, .opened(.failure(.notRecognised))), at: t)
            if let retry = eff.armedAlarms(kind: .retry).first {
                t = retry.dueMs + 10
                driver.sendRaw(.fired(epoch: ep, retry), at: t)
                t += 50
            }
        }

        XCTAssertFalse(driver.machine.state.wanted)
        XCTAssertEqual(driver.machine.terminalReason, .repeatedlyRefused)
        XCTAssertTrue(driver.machine.state.refusals.isEmpty, "Active state.refusals must still clear on halt")
        XCTAssertEqual(recordedAttempts.count, 4)

        // SenderMachine preserves exact refusal attempt IDs and timestamps through halt.
        XCTAssertEqual(driver.machine.lastHaltRefusals, recordedAttempts)
        XCTAssertGreaterThanOrEqual(driver.machine.lastHaltRefusals.count, Timing.senderRefusalHaltCount)
        XCTAssertGreaterThanOrEqual(driver.machine.lastHaltRefusalSpanMs, Timing.senderRefusalHaltSpanMs)
        let expectedSpan = (recordedAttempts.values.max() ?? 0) &- (recordedAttempts.values.min() ?? 0)
        XCTAssertEqual(driver.machine.lastHaltRefusalSpanMs, expectedSpan)

        // Starting a new run clears preserved refusal history.
        driver.sendRaw(.start(TestFixtures.peerID, revision: TestFixtures.revision1), at: t + 100)
        XCTAssertTrue(driver.machine.lastHaltRefusals.isEmpty)
        XCTAssertEqual(driver.machine.lastHaltRefusalSpanMs, 0)

        // A non-refusal halt (e.g., user stop) leaves lastHaltRefusals empty.
        let ep2 = driver.machine.state.epoch
        driver.sendRaw(.permission(ep2, granted: true), at: t + 110)
        driver.sendRaw(.capture(ep2, .running), at: t + 120)
        if let firstAttempt = driver.machine.state.staged?.id {
            _ = driver.sendRaw(.link(epoch: ep2, id: firstAttempt, .opened(.failure(.notRecognised))), at: t + 200)
            XCTAssertEqual(driver.machine.state.refusals.count, 1)
        }
        driver.sendRaw(.stop, at: t + 250)
        XCTAssertEqual(driver.machine.terminalReason, .userStopped)
        XCTAssertTrue(driver.machine.lastHaltRefusals.isEmpty)
    }
}
