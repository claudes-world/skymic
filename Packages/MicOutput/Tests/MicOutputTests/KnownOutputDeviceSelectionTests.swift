// SPDX-License-Identifier: MIT
import CoreAudio
import Foundation
import MicLinkCore
import XCTest

@testable import MicOutput

final class KnownOutputDeviceSelectionTests: XCTestCase {
    private func makeDescriptor(
        id: AudioObjectID,
        uid: String,
        isAlive: Bool = true,
        channels: Int = 2,
        rate: Double = 48_000,
        streamFormatValid: Bool = true
    ) -> AudioDeviceDescriptor {
        AudioDeviceDescriptor(
            deviceID: id,
            uid: uid,
            isAlive: isAlive,
            outputChannels: channels,
            sampleRate: rate,
            streamFormatValid: streamFormatValid,
            bufferFrameSize: 512,
            deviceLatencyFrames: 0,
            safetyOffsetFrames: 0,
            streamLatencyFrames: 0
        )
    }

    func testOrderedListPrefersSkyMicOverBlackHole2ch() {
        XCTAssertEqual(
            KnownOutputDevices.orderedUIDs,
            ["do.claude.skymic_UID", "BlackHole2ch_UID"]
        )
        XCTAssertEqual(KnownOutputDevices.displayName(forUID: "do.claude.skymic_UID"), "SkyMic")
        XCTAssertEqual(KnownOutputDevices.displayName(forUID: "BlackHole2ch_UID"), "BlackHole 2ch")
        XCTAssertNil(KnownOutputDevices.displayName(forUID: "BuiltInSpeakerDevice"))
    }

    func testChoosesSkyMicFirstWhenBothSkyMicAndBlackHoleArePresent() {
        let backend = FakeOutputBackend()
        backend.setDevices([
            makeDescriptor(id: 50, uid: KnownOutputDevices.blackHole2ch.uid),
            makeDescriptor(id: 60, uid: KnownOutputDevices.skyMic.uid),
        ])

        let output = BlackHoleOutput(backend: backend, watchdogNowNs: { 10_000_000_000 })
        let runningExp = expectation(description: "running on SkyMic")
        output.onState = { _, state in
            if case .running = state {
                runningExp.fulfill()
            }
        }
        output.setRunning(true, token: 1)
        wait(for: [runningExp], timeout: 15.0)

        let snap = output.metricsSnapshot()
        XCTAssertEqual(snap.boundDeviceUID, KnownOutputDevices.skyMic.uid)
        XCTAssertEqual(snap.boundDeviceID, 60)

        output.stopAndWait(token: 2)
    }

    func testFallsBackToBlackHoleWhenSkyMicIsMissing() {
        let backend = FakeOutputBackend()
        backend.setDevices([
            makeDescriptor(id: 10, uid: "BuiltInSpeakerDevice"),
            makeDescriptor(id: 50, uid: KnownOutputDevices.blackHole2ch.uid),
        ])

        let output = BlackHoleOutput(backend: backend, watchdogNowNs: { 10_000_000_000 })
        let runningExp = expectation(description: "running on BlackHole 2ch fallback")
        output.onState = { _, state in
            if case .running = state {
                runningExp.fulfill()
            }
        }
        output.setRunning(true, token: 1)
        wait(for: [runningExp], timeout: 15.0)

        let snap = output.metricsSnapshot()
        XCTAssertEqual(snap.boundDeviceUID, KnownOutputDevices.blackHole2ch.uid)
        XCTAssertEqual(snap.boundDeviceID, 50)

        output.stopAndWait(token: 2)
    }

    func testSwitchesFromBlackHoleToSkyMicWhenSkyMicArrivesAndBackWhenRemoved() {
        let backend = FakeOutputBackend()
        let blackHole = makeDescriptor(id: 50, uid: KnownOutputDevices.blackHole2ch.uid)
        let skyMic = makeDescriptor(id: 60, uid: KnownOutputDevices.skyMic.uid)
        backend.setDevices([blackHole])

        let output = BlackHoleOutput(backend: backend, watchdogNowNs: { 10_000_000_000 })
        let initialExp = expectation(description: "initial running on BlackHole")
        let upgradedExp = expectation(description: "rebuilt onto SkyMic")
        let fallbackExp = expectation(description: "rebuilt back to BlackHole")

        output.onState = { [weak output] _, state in
            guard case .running = state, let uid = output?.metricsSnapshot().boundDeviceUID else {
                return
            }
            if uid == KnownOutputDevices.blackHole2ch.uid {
                if !initialExp.isInverted {
                    initialExp.fulfill()
                }
            } else if uid == KnownOutputDevices.skyMic.uid {
                upgradedExp.fulfill()
            }
        }

        output.setRunning(true, token: 1)
        wait(for: [initialExp], timeout: 15.0)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceUID, KnownOutputDevices.blackHole2ch.uid)

        // Install SkyMic alongside BlackHole -> output rebuilds onto higher-priority SkyMic.
        backend.setDevices([blackHole, skyMic])
        backend.emitSystemEvent(.deviceListChanged)
        wait(for: [upgradedExp], timeout: 15.0)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceUID, KnownOutputDevices.skyMic.uid)

        // Uninstall SkyMic while BlackHole stays -> rebuilds back to BlackHole fallback.
        output.onState = { [weak output] _, state in
            if case .running = state, output?.metricsSnapshot().boundDeviceUID == KnownOutputDevices.blackHole2ch.uid {
                fallbackExp.fulfill()
            }
        }
        backend.setDevices([blackHole])
        backend.emitSystemEvent(.deviceListChanged)
        wait(for: [fallbackExp], timeout: 15.0)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceUID, KnownOutputDevices.blackHole2ch.uid)

        output.stopAndWait(token: 2)
    }

    func testRefusesUnknownDevicesWhenNeitherKnownUIDIsPresent() {
        let backend = FakeOutputBackend()
        backend.setDevices([
            makeDescriptor(id: 10, uid: "BuiltInSpeakerDevice"),
            makeDescriptor(id: 11, uid: "com.example.othervirtual"),
        ])

        let output = BlackHoleOutput(backend: backend, watchdogNowNs: { 10_000_000_000 })
        let missingExp = expectation(description: "deviceMissing")
        output.onState = { _, state in
            if case .deviceMissing = state {
                missingExp.fulfill()
            }
        }
        output.setRunning(true, token: 1)
        wait(for: [missingExp], timeout: 15.0)
        XCTAssertNil(output.metricsSnapshot().boundDeviceUID)

        output.stopAndWait(token: 2)
    }

    func testDefaultPreferredRecheckIntervalIsFiveSeconds() {
        XCTAssertEqual(BlackHoleOutput.preferredRecheckIntervalNs, 5_000_000_000)
    }

    func testCapabilityAwareSelectorSkipsUnhealthySkyMicForUsableBlackHole() {
        let unhealthySkyMic = makeDescriptor(
            id: 60,
            uid: KnownOutputDevices.skyMic.uid,
            isAlive: true,
            channels: 0,
            rate: 0,
            streamFormatValid: false
        )
        let healthyBlackHole = makeDescriptor(id: 50, uid: KnownOutputDevices.blackHole2ch.uid)

        let chosen = KnownOutputDevices.selectPreferredUsable(
            from: [unhealthySkyMic, healthyBlackHole],
            orderedUIDs: KnownOutputDevices.orderedUIDs
        )
        XCTAssertEqual(chosen?.uid, KnownOutputDevices.blackHole2ch.uid)

        let noneUsable = KnownOutputDevices.selectPreferredUsable(
            from: [unhealthySkyMic],
            orderedUIDs: KnownOutputDevices.orderedUIDs
        )
        XCTAssertNil(noneUsable)
    }

    func testUnhealthySkyMicFallsBackToBlackHoleAndRecoversWithoutDeviceListEvent() {
        let backend = FakeOutputBackend()
        let unhealthySkyMic = makeDescriptor(
            id: 60,
            uid: KnownOutputDevices.skyMic.uid,
            isAlive: true,
            channels: 0,
            rate: 0,
            streamFormatValid: false
        )
        let healthyBlackHole = makeDescriptor(id: 50, uid: KnownOutputDevices.blackHole2ch.uid)
        backend.setDevices([unhealthySkyMic, healthyBlackHole])

        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogNowNs: { 10_000_000_000 },
            preferredRecheckIntervalNs: 25_000_000
        )

        let fallbackExp = expectation(description: "running on BlackHole fallback")
        let recoveredExp = expectation(description: "recovered onto SkyMic without device-list event")
        output.onState = { [weak output] _, state in
            guard case .running = state, let uid = output?.metricsSnapshot().boundDeviceUID else { return }
            if uid == KnownOutputDevices.blackHole2ch.uid {
                fallbackExp.fulfill()
            } else if uid == KnownOutputDevices.skyMic.uid {
                recoveredExp.fulfill()
            }
        }

        output.setRunning(true, token: 1)
        wait(for: [fallbackExp], timeout: 15.0)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceUID, KnownOutputDevices.blackHole2ch.uid)
        XCTAssertTrue(output.testingIsPreferredRecheckArmed, "Recheck must be armed while on fallback")

        // SkyMic becomes healthy WITHOUT emitting .deviceListChanged!
        let healthySkyMic = makeDescriptor(id: 60, uid: KnownOutputDevices.skyMic.uid)
        backend.setDevices([healthySkyMic, healthyBlackHole])

        wait(for: [recoveredExp], timeout: 15.0)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceUID, KnownOutputDevices.skyMic.uid)
        XCTAssertFalse(output.testingIsPreferredRecheckArmed, "Recheck must disarm once primary SkyMic is active")

        // Confirm zero further rechecks while running on primary SkyMic.
        let countAfterRecovery = backend.findDeviceMainThreadChecks.count
        usleep(100_000)
        XCTAssertEqual(backend.findDeviceMainThreadChecks.count, countAfterRecovery)

        output.stopAndWait(token: 2)
    }

    func testUnhealthySkyMicAloneRecoversWithoutDeviceListEvent() {
        let backend = FakeOutputBackend()
        let unhealthySkyMic = makeDescriptor(
            id: 60,
            uid: KnownOutputDevices.skyMic.uid,
            isAlive: true,
            channels: 0,
            rate: 0,
            streamFormatValid: false
        )
        backend.setDevices([unhealthySkyMic])

        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogNowNs: { 10_000_000_000 },
            preferredRecheckIntervalNs: 25_000_000
        )

        let failedExp = expectation(description: "failed on unreadable SkyMic")
        let returnedExp = expectation(description: "onDeviceReturned fired without device-list event")
        let runningExp = expectation(description: "running on recovered SkyMic")

        output.onState = { _, state in
            if case .failed = state {
                failedExp.fulfill()
            } else if case .running = state {
                runningExp.fulfill()
            }
        }
        output.onDeviceReturned = {
            returnedExp.fulfill()
        }

        output.setRunning(true, token: 1)
        wait(for: [failedExp], timeout: 15.0)
        XCTAssertTrue(output.testingIsPreferredRecheckArmed, "Recheck must be armed while unavailable")

        // Recover SkyMic capabilities on the SAME deviceID without emitting .deviceListChanged!
        backend.setDevices([makeDescriptor(id: 60, uid: KnownOutputDevices.skyMic.uid)])
        wait(for: [returnedExp], timeout: 15.0)

        output.setRunning(true, token: 2)
        wait(for: [runningExp], timeout: 15.0)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceUID, KnownOutputDevices.skyMic.uid)
        XCTAssertFalse(output.testingIsPreferredRecheckArmed)

        output.stopAndWait(token: 3)
    }

    func testMissingDeviceRecoversWithoutDeviceListEvent() {
        let backend = FakeOutputBackend()
        backend.setDevices([])

        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogNowNs: { 10_000_000_000 },
            preferredRecheckIntervalNs: 25_000_000
        )

        let missingExp = expectation(description: "deviceMissing when absent")
        let returnedExp = expectation(description: "onDeviceReturned without device-list event")
        let runningExp = expectation(description: "running after retry")

        output.onState = { _, state in
            if case .deviceMissing = state {
                missingExp.fulfill()
            } else if case .running = state {
                runningExp.fulfill()
            }
        }
        output.onDeviceReturned = {
            returnedExp.fulfill()
        }

        output.setRunning(true, token: 1)
        wait(for: [missingExp], timeout: 15.0)
        XCTAssertTrue(output.testingIsPreferredRecheckArmed)

        backend.setDevices([makeDescriptor(id: 60, uid: KnownOutputDevices.skyMic.uid)])
        wait(for: [returnedExp], timeout: 15.0)

        output.setRunning(true, token: 2)
        wait(for: [runningExp], timeout: 15.0)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceUID, KnownOutputDevices.skyMic.uid)
        XCTAssertFalse(output.testingIsPreferredRecheckArmed)

        output.stopAndWait(token: 3)
    }

    func testPrimarySkyMicNeverArmsRecheckTimer() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeDescriptor(id: 60, uid: KnownOutputDevices.skyMic.uid)])

        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogNowNs: { 10_000_000_000 },
            preferredRecheckIntervalNs: 20_000_000
        )
        let runningExp = expectation(description: "running on primary SkyMic")
        output.onState = { _, state in
            if case .running = state { runningExp.fulfill() }
        }

        output.setRunning(true, token: 1)
        wait(for: [runningExp], timeout: 15.0)
        XCTAssertFalse(output.testingIsPreferredRecheckArmed)

        let countAtRunning = backend.findDeviceMainThreadChecks.count
        usleep(120_000)
        XCTAssertEqual(backend.findDeviceMainThreadChecks.count, countAtRunning)

        output.stopAndWait(token: 2)
    }
}
