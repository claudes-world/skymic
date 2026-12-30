// SPDX-License-Identifier: MIT

import XCTest
@testable import MicLinkCore

final class RestartPolicyTests: XCTestCase {
    func testDoublingBackoffUpToFiveRestartsInTenSecondsAndSeparateAccounting() {
        var policy = RestartPolicy()

        let expectedDelays: [Double] = [0.1, 0.2, 0.4, 0.8, 1.6]
        for (index, expected) in expectedDelays.enumerated() {
            let delay = policy.requestRestart(at: Double(index))
            XCTAssertNotNil(delay, "Restart \(index + 1) should be allowed")
            XCTAssertEqual(delay ?? -1, expected, accuracy: 1e-9)
        }

        // Scheduling alone increments scheduledRetries, NOT actualUnitRestarts.
        XCTAssertEqual(policy.scheduledRetries, 5)
        XCTAssertEqual(policy.actualUnitRestarts, 0)
        XCTAssertEqual(policy.totalRestarts, 0)

        // Recording actual starts and recoveries updates them independently.
        policy.recordReplacementUnitStart()
        policy.recordSuccessfulRecovery()
        policy.recordScheduledRetryCancelled()
        XCTAssertEqual(policy.actualUnitRestarts, 1)
        XCTAssertEqual(policy.successfulRecoveries, 1)
        XCTAssertEqual(policy.cancelledRetries, 1)

        // 6th restart inside the 10-second window must be denied.
        XCTAssertNil(policy.requestRestart(at: 9.5))
        XCTAssertEqual(policy.attemptNumber, 6)
    }

    func testImmediateRebuildConsumesSameFiveInTenSecondsBudget() {
        var policy = RestartPolicy()
        for i in 0..<5 {
            XCTAssertTrue(policy.requestImmediateRebuild(at: Double(i)), "Rebuild \(i + 1) should be allowed")
            policy.recordReplacementUnitStart()
        }
        // 6th rebuild inside 10s must be denied.
        XCTAssertFalse(policy.requestImmediateRebuild(at: 9.0))
        XCTAssertEqual(policy.actualUnitRestarts, 5)

        // After window expires, allowed again.
        XCTAssertTrue(policy.requestImmediateRebuild(at: 10.5))
    }

    func testSlidingWindowExpiresOldRestarts() {
        var policy = RestartPolicy()

        XCTAssertEqual(policy.requestRestart(at: 0.0) ?? -1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(policy.requestRestart(at: 1.0) ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertEqual(policy.requestRestart(at: 2.0) ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertEqual(policy.requestRestart(at: 3.0) ?? -1, 0.8, accuracy: 1e-9)
        XCTAssertEqual(policy.requestRestart(at: 4.0) ?? -1, 1.6, accuracy: 1e-9)
        XCTAssertNil(policy.requestRestart(at: 9.99))

        // At t = 10.0, t = 0.0 falls out of the 10-second window -> 4 remain + 1 new = 5th slot (1.6s).
        let delayAt10 = policy.requestRestart(at: 10.0)
        XCTAssertNotNil(delayAt10)
        XCTAssertEqual(delayAt10 ?? -1, 1.6, accuracy: 1e-9)
        XCTAssertEqual(policy.scheduledRetries, 6)

        // After all previous timestamps expire, backoff resets to 0.1s.
        let freshDelay = policy.requestRestart(at: 25.0)
        XCTAssertEqual(freshDelay ?? -1, 0.1, accuracy: 1e-9)
    }

    func testSilentStartsAllowedAtMostTwiceInARow() {
        var policy = RestartPolicy()

        XCTAssertEqual(policy.requestRestartAfterSilence(at: 2.0) ?? -1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(policy.consecutiveSilentStarts, 1)

        XCTAssertEqual(policy.requestRestartAfterSilence(at: 4.1) ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertEqual(policy.consecutiveSilentStarts, 2)

        // Third consecutive silent start is refused even though the 10s window has room.
        XCTAssertNil(policy.requestRestartAfterSilence(at: 6.3))
        XCTAssertEqual(policy.scheduledRetries, 2)
    }

    func testAudioReceivedClearsConsecutiveSilentStarts() {
        var policy = RestartPolicy()

        XCTAssertNotNil(policy.requestRestartAfterSilence(at: 2.0))
        XCTAssertNotNil(policy.requestRestartAfterSilence(at: 4.1))
        XCTAssertNil(policy.requestRestartAfterSilence(at: 6.3))

        policy.recordAudioReceived()
        XCTAssertEqual(policy.consecutiveSilentStarts, 0)

        // Now silent restarts are permitted again (still subject to the 5-in-10s window).
        XCTAssertEqual(policy.requestRestartAfterSilence(at: 7.0) ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertEqual(policy.requestRestartAfterSilence(at: 9.4) ?? -1, 0.8, accuracy: 1e-9)
        XCTAssertNil(policy.requestRestartAfterSilence(at: 11.9))
    }

    func testSilentStartRespectsWindowBudget() {
        var policy = RestartPolicy()

        // Spend 4 normal restarts.
        for i in 0..<4 {
            XCTAssertNotNil(policy.requestRestart(at: Double(i)))
        }

        // First silent restart takes the 5th slot.
        XCTAssertEqual(policy.requestRestartAfterSilence(at: 5.0) ?? -1, 1.6, accuracy: 1e-9)
        // Second silent restart hits the window limit.
        XCTAssertNil(policy.requestRestartAfterSilence(at: 7.0))
    }

    func testResetWindowPreservesCumulativeCounts() {
        var policy = RestartPolicy()
        for i in 0..<5 {
            XCTAssertNotNil(policy.requestRestart(at: Double(i)))
            policy.recordReplacementUnitStart()
        }
        XCTAssertNil(policy.requestRestart(at: 5.0))

        policy.resetWindow()
        XCTAssertEqual(policy.actualUnitRestarts, 5)
        XCTAssertEqual(policy.scheduledRetries, 5)
        XCTAssertEqual(policy.requestRestart(at: 5.1) ?? -1, 0.1, accuracy: 1e-9)
        policy.recordReplacementUnitStart()
        XCTAssertEqual(policy.actualUnitRestarts, 6)

        policy.resetAll()
        XCTAssertEqual(policy.actualUnitRestarts, 0)
        XCTAssertEqual(policy.scheduledRetries, 0)
        XCTAssertEqual(policy.cancelledRetries, 0)
        XCTAssertEqual(policy.successfulRecoveries, 0)
        XCTAssertEqual(policy.attemptNumber, 1)
    }

    func testStallAndSilentStartThresholds() {
        let policy = RestartPolicy()

        XCTAssertFalse(policy.isStalled(lastCallbackAt: 10.0, now: 10.5))
        XCTAssertFalse(policy.isStalled(lastCallbackAt: 10.0, now: 11.0))
        XCTAssertTrue(policy.isStalled(lastCallbackAt: 10.0, now: 11.001))

        XCTAssertFalse(policy.isSilentStartExpired(startedAt: 10.0, now: 11.999))
        XCTAssertTrue(policy.isSilentStartExpired(startedAt: 10.0, now: 12.0))
        XCTAssertTrue(policy.isSilentStartExpired(startedAt: 10.0, now: 12.5))
    }

    func testVoiceProcessingOnlyOnOffDefaultsToOff() {
        XCTAssertEqual(VoiceProcessing.allCases, [.off, .on])
        XCTAssertEqual(CaptureSettings().voiceProcessing, .off)
        XCTAssertFalse(VoiceProcessing.off.isEnabled)
        XCTAssertTrue(VoiceProcessing.on.isEnabled)
    }
}
