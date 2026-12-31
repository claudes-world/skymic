// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MicLinkCore
import MicOutput
import os
import XCTest

final class IdleOutputWatcherRecoveryTests: XCTestCase {
    func testIdleWatcherRecoversFromFallbackToSkyMicWithoutDeviceEvent() {
        let currentDevice = OSAllocatedUnfairLock<KnownOutputDevice?>(
            initialState: KnownOutputDevices.blackHole2ch
        )
        let observed = OSAllocatedUnfairLock<[KnownOutputDevice?]>(initialState: [])

        let watcher = IdleBlackHolePresenceWatcher(
            probe: { currentDevice.withLock { $0 } },
            recheckIntervalNs: 25_000_000,
            installSystemListener: false
        )

        let fallbackExp = expectation(description: "initial BlackHole fallback reported")
        let skyMicExp = expectation(description: "recovered SkyMic reported without device-list event")

        watcher.start { device in
            observed.withLock { $0.append(device) }
            if device == KnownOutputDevices.blackHole2ch {
                fallbackExp.fulfill()
            } else if device == KnownOutputDevices.skyMic {
                skyMicExp.fulfill()
            }
        }

        wait(for: [fallbackExp], timeout: 15.0)
        XCTAssertTrue(watcher.isRecheckTimerArmedForTesting, "Recheck timer must be armed while started")

        // SkyMic becomes usable without emitting any Core Audio device-list event.
        currentDevice.withLock { $0 = KnownOutputDevices.skyMic }
        wait(for: [skyMicExp], timeout: 15.0)
        XCTAssertTrue(watcher.isRecheckTimerArmedForTesting, "Recheck timer remains armed while SkyMic is selected (M10)")
        XCTAssertEqual(
            observed.withLock { $0 },
            [KnownOutputDevices.blackHole2ch, KnownOutputDevices.skyMic]
        )

        watcher.stop()
        XCTAssertFalse(watcher.isRecheckTimerArmedForTesting, "Recheck timer must disarm on stop")
    }

    func testIdleWatcherRecoversFromNothingToSkyMicWithoutDeviceEvent() {
        let currentDevice = OSAllocatedUnfairLock<KnownOutputDevice?>(initialState: nil)
        let nilExp = expectation(description: "initial nil reported")
        let skyMicExp = expectation(description: "recovered SkyMic reported")

        let watcher = IdleBlackHolePresenceWatcher(
            probe: { currentDevice.withLock { $0 } },
            recheckIntervalNs: 25_000_000,
            installSystemListener: false
        )

        watcher.start { device in
            if device == nil {
                nilExp.fulfill()
            } else if device == KnownOutputDevices.skyMic {
                skyMicExp.fulfill()
            }
        }

        wait(for: [nilExp], timeout: 15.0)
        XCTAssertTrue(watcher.isRecheckTimerArmedForTesting)

        currentDevice.withLock { $0 = KnownOutputDevices.skyMic }
        wait(for: [skyMicExp], timeout: 15.0)
        XCTAssertTrue(watcher.isRecheckTimerArmedForTesting)

        watcher.stop()
        XCTAssertFalse(watcher.isRecheckTimerArmedForTesting)
    }

    func testIdleWatcherDetectsSkyMicLossToBlackHoleWithoutDeviceEvent() {
        let currentDevice = OSAllocatedUnfairLock<KnownOutputDevice?>(
            initialState: KnownOutputDevices.skyMic
        )
        let observed = OSAllocatedUnfairLock<[KnownOutputDevice?]>(initialState: [])

        let watcher = IdleBlackHolePresenceWatcher(
            probe: { currentDevice.withLock { $0 } },
            recheckIntervalNs: 25_000_000,
            installSystemListener: false
        )

        let skyMicExp = expectation(description: "initial SkyMic reported")
        let fallbackExp = expectation(description: "degraded fallback to BlackHole reported without device-list event")

        watcher.start { device in
            observed.withLock { $0.append(device) }
            if device == KnownOutputDevices.skyMic {
                skyMicExp.fulfill()
            } else if device == KnownOutputDevices.blackHole2ch {
                fallbackExp.fulfill()
            }
        }

        wait(for: [skyMicExp], timeout: 15.0)
        XCTAssertTrue(watcher.isRecheckTimerArmedForTesting, "Timer must stay armed while SkyMic is selected")

        // SkyMic loses capabilities while staying enumerated (no device-list event emitted).
        currentDevice.withLock { $0 = KnownOutputDevices.blackHole2ch }
        wait(for: [fallbackExp], timeout: 15.0)
        XCTAssertEqual(
            observed.withLock { $0 },
            [KnownOutputDevices.skyMic, KnownOutputDevices.blackHole2ch]
        )

        watcher.stop()
        XCTAssertFalse(watcher.isRecheckTimerArmedForTesting)
    }

    func testIdleWatcherDetectsSkyMicLossToNilAndStopsRechecksAfterStop() {
        let currentDevice = OSAllocatedUnfairLock<KnownOutputDevice?>(
            initialState: KnownOutputDevices.skyMic
        )
        let probeCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

        let watcher = IdleBlackHolePresenceWatcher(
            probe: {
                probeCalls.withLock { $0 += 1 }
                return currentDevice.withLock { $0 }
            },
            recheckIntervalNs: 25_000_000,
            installSystemListener: false
        )

        let skyMicExp = expectation(description: "initial SkyMic reported")
        let nilExp = expectation(description: "SkyMic loss to nil reported without device-list event")

        watcher.start { device in
            if device == KnownOutputDevices.skyMic {
                skyMicExp.fulfill()
            } else if device == nil {
                nilExp.fulfill()
            }
        }

        wait(for: [skyMicExp], timeout: 15.0)
        currentDevice.withLock { $0 = nil }
        wait(for: [nilExp], timeout: 15.0)

        watcher.stop()
        XCTAssertFalse(watcher.isRecheckTimerArmedForTesting)
        // Synchronously drain any already-queued probe work on the watcher's serial queue
        // before sampling `callsAfterStop` so a slow `.utility` thread pause cannot race.
        watcher.flushQueueForTesting()
        let callsAfterStop = probeCalls.withLock { $0 }
        usleep(100_000)
        watcher.flushQueueForTesting()
        XCTAssertEqual(probeCalls.withLock { $0 }, callsAfterStop)
    }

    func testCoreAudioOverloadStatusLineWithInjectedPlugInCount() {
        let injectedCount = OSAllocatedUnfairLock<Int?>(initialState: 199)
        let readCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let checker = CoreAudioOverloadChecker(readPlugInCount: {
            readCalls.withLock { $0 += 1 }
            return injectedCount.withLock { $0 }
        })

        let belowExp = expectation(description: "below threshold 199 is not overloaded")
        checker.checkOnce { overloaded in
            XCTAssertFalse(overloaded)
            belowExp.fulfill()
        }
        wait(for: [belowExp], timeout: 15.0)
        XCTAssertEqual(readCalls.withLock { $0 }, 1)

        var idleState = MachineState()
        idleState.listener = .listening(address: "100.64.0.1", index: 3, port: 47611)
        idleState.output = .stopped
        let normalModel = MacReceiverModel.from(
            machineState: idleState,
            pairedDevice: nil,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: false,
            audioOverloaded: false
        )
        XCTAssertNotEqual(normalModel.connectionStateSubtitle, "macOS audio is overloaded. Restart your Mac.")

        injectedCount.withLock { $0 = 200 }
        let atThresholdExp = expectation(description: "threshold 200 is overloaded")
        checker.checkOnce { overloaded in
            XCTAssertTrue(overloaded)
            atThresholdExp.fulfill()
        }
        wait(for: [atThresholdExp], timeout: 15.0)
        XCTAssertEqual(readCalls.withLock { $0 }, 2)

        let startupOverloaded = MacReceiverModel.from(
            machineState: idleState,
            pairedDevice: nil,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: false,
            audioOverloaded: true
        )
        XCTAssertEqual(startupOverloaded.connectionStateSubtitle, "macOS audio is overloaded. Restart your Mac.")

        var failedOutputState = idleState
        failedOutputState.output = .failed("AudioUnitStart failed")
        let failedOverloaded = MacReceiverModel.from(
            machineState: failedOutputState,
            pairedDevice: nil,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: false,
            audioOverloaded: true
        )
        XCTAssertEqual(failedOverloaded.connectionStateSubtitle, "macOS audio is overloaded. Restart your Mac.")

        injectedCount.withLock { $0 = nil }
        let nilExp = expectation(description: "unreadable plug-in count is not overloaded")
        checker.checkOnce { overloaded in
            XCTAssertFalse(overloaded)
            nilExp.fulfill()
        }
        wait(for: [nilExp], timeout: 15.0)
        XCTAssertEqual(readCalls.withLock { $0 }, 3)

        XCTAssertTrue(MacAppComposer.didOutputStartFail(from: .starting, to: .failed("err")))
        XCTAssertTrue(MacAppComposer.didOutputStartFail(from: .starting, to: .deviceMissing))
        XCTAssertFalse(MacAppComposer.didOutputStartFail(from: .stopped, to: .running))
        XCTAssertFalse(MacAppComposer.didOutputStartFail(from: .failed("a"), to: .failed("b")))
    }
}
