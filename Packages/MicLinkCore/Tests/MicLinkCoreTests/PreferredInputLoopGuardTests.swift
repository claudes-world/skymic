// SPDX-License-Identifier: MIT

import XCTest
@testable import MicLinkCore

final class PreferredInputLoopGuardTests: XCTestCase {
    func testSkipsWhenDesiredInputAlreadyActiveAndPreferred() {
        var loopGuard = PreferredInputLoopGuard()
        let allowed = loopGuard.shouldApply(
            desiredUID: "built-in-mic",
            currentInputUID: "built-in-mic",
            currentPreferredUID: "built-in-mic",
            isTopologyChange: false,
            now: 1.0
        )
        XCTAssertFalse(allowed)
        XCTAssertEqual(loopGuard.suppressedCount, 0)
    }

    func testSuppressesImmediateEchoAndRepeatedOverrides() {
        var loopGuard = PreferredInputLoopGuard(cooldownSeconds: 2.0, maxAttemptsPerRoute: 2)

        // Activation / first attempt allowed when currently on Bluetooth HFP.
        XCTAssertTrue(loopGuard.shouldApply(
            desiredUID: "built-in-mic",
            currentInputUID: "bt-hfp",
            currentPreferredUID: nil,
            isTopologyChange: true,
            now: 10.0
        ))

        // Immediate route-change echo 50ms later while iOS still reports bt-hfp -> suppressed by cooldown.
        XCTAssertFalse(loopGuard.shouldApply(
            desiredUID: "built-in-mic",
            currentInputUID: "bt-hfp",
            currentPreferredUID: "built-in-mic",
            isTopologyChange: false,
            now: 10.05
        ))
        XCTAssertEqual(loopGuard.suppressedCount, 1)

        // After cooldown expires, second attempt is allowed.
        XCTAssertTrue(loopGuard.shouldApply(
            desiredUID: "built-in-mic",
            currentInputUID: "bt-hfp",
            currentPreferredUID: nil,
            isTopologyChange: false,
            now: 12.5
        ))

        // After 2 attempts on the same route topology, further non-topology retries are suppressed even after cooldown.
        XCTAssertFalse(loopGuard.shouldApply(
            desiredUID: "built-in-mic",
            currentInputUID: "bt-hfp",
            currentPreferredUID: nil,
            isTopologyChange: false,
            now: 20.0
        ))
        XCTAssertEqual(loopGuard.suppressedCount, 2)
    }

    func testTopologyChangeResetsPerRouteLimitButWindowCircuitBreakerStillProtects() {
        var loopGuard = PreferredInputLoopGuard(
            cooldownSeconds: 2.0,
            maxAttemptsPerRoute: 2,
            windowSeconds: 10.0,
            maxAttemptsInWindow: 3
        )

        // 3 topology changes within 10s succeed.
        XCTAssertTrue(loopGuard.shouldApply(desiredUID: "built-in", currentInputUID: "bt-1", currentPreferredUID: nil, isTopologyChange: true, now: 1.0))
        XCTAssertTrue(loopGuard.shouldApply(desiredUID: "built-in", currentInputUID: "bt-2", currentPreferredUID: nil, isTopologyChange: true, now: 2.0))
        XCTAssertTrue(loopGuard.shouldApply(desiredUID: "built-in", currentInputUID: "bt-3", currentPreferredUID: nil, isTopologyChange: true, now: 3.0))

        // 4th within 10s hits the sliding window circuit breaker.
        XCTAssertFalse(loopGuard.shouldApply(desiredUID: "built-in", currentInputUID: "bt-4", currentPreferredUID: nil, isTopologyChange: true, now: 4.0))
        XCTAssertEqual(loopGuard.suppressedCount, 1)

        // Once the 10s window expires, applies cleanly again.
        XCTAssertTrue(loopGuard.shouldApply(desiredUID: "built-in", currentInputUID: "bt-4", currentPreferredUID: nil, isTopologyChange: true, now: 12.0))
    }
}
