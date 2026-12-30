// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicOutputRT
import CoreAudio
import Foundation
import MicLinkCore
import os
import XCTest

@testable import MicOutput

internal final class FakeOutputUnit: OutputUnitHandle, @unchecked Sendable {
    let deviceID: AudioObjectID
    let deviceUID: String
    let requiredUID: String
    let deviceSampleRate: Double
    let deviceBufferFrames: UInt32
    let timing: StreamTiming
    let createdNs: UInt64

    private let rtState: SendableRTStateRef
    private let readBackOverride: AudioObjectID?
    private let uidReadBackOverride: String?
    private let startError: Error?
    private let bindingQueryHook: (@Sendable (FakeOutputUnit) -> Void)?
    private let uidQueryHook: (@Sendable (FakeOutputUnit) -> Void)?
    private let startHook: (@Sendable (FakeOutputUnit) throws -> Void)?
    private let onStart: (@Sendable (FakeOutputUnit) -> Void)?
    private let onStop: (@Sendable (FakeOutputUnit) -> Void)?

    private struct State {
        var started = false
        var startCallCount = 0
        var startAttemptCount = 0
        var startCancelledCount = 0
        var stopAndDisposeCallCount = 0
        var startRanOnMainThread: Bool?
        var renderEnabledDuringStart: Bool?
        var hardwareStartCompletedNs: UInt64?
        var firstStopEnteredNs: UInt64?
        var ioTimer: DispatchSourceTimer?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let ioQueue = DispatchQueue(label: "test.fake-output-unit.io", qos: .userInteractive)
    private let driveRenderCallbacks: Bool

    init(
        descriptor: AudioDeviceDescriptor,
        requiredUID: String = BlackHoleOutput.requiredDeviceUID,
        clientFormat: PCMFormat,
        rtState: SendableRTStateRef,
        readBackOverride: AudioObjectID? = nil,
        uidReadBackOverride: String? = nil,
        startError: Error? = nil,
        bindingQueryHook: (@Sendable (FakeOutputUnit) -> Void)? = nil,
        uidQueryHook: (@Sendable (FakeOutputUnit) -> Void)? = nil,
        startHook: (@Sendable (FakeOutputUnit) throws -> Void)? = nil,
        driveRenderCallbacks: Bool = false,
        onStart: (@Sendable (FakeOutputUnit) -> Void)? = nil,
        onStop: (@Sendable (FakeOutputUnit) -> Void)? = nil
    ) {
        self.deviceID = descriptor.deviceID
        self.deviceUID = descriptor.uid
        self.requiredUID = requiredUID
        self.deviceSampleRate = descriptor.sampleRate
        self.deviceBufferFrames = descriptor.bufferFrameSize
        self.createdNs = DispatchTime.now().uptimeNanoseconds
        self.rtState = rtState
        self.readBackOverride = readBackOverride
        self.uidReadBackOverride = uidReadBackOverride
        self.startError = startError
        self.bindingQueryHook = bindingQueryHook
        self.uidQueryHook = uidQueryHook
        self.startHook = startHook
        self.driveRenderCallbacks = driveRenderCallbacks
        self.onStart = onStart
        self.onStop = onStop

        let ioSeconds = descriptor.sampleRate > 0 ? Double(descriptor.bufferFrameSize) / descriptor.sampleRate : 0
        let totalLatency = UInt64(descriptor.deviceLatencyFrames)
            + UInt64(descriptor.safetyOffsetFrames)
            + UInt64(descriptor.streamLatencyFrames)
        let latSeconds = descriptor.sampleRate > 0 ? Double(totalLatency) / descriptor.sampleRate : 0
        self.timing = StreamTiming(
            clientFormat,
            buffer: ioSeconds,
            latency: latSeconds
        )
    }

    deinit {
        stopAndDispose()
    }

    var startCallCount: Int { lock.withLock { $0.startCallCount } }
    var startAttemptCount: Int { lock.withLock { $0.startAttemptCount } }
    var startCancelledCount: Int { lock.withLock { $0.startCancelledCount } }
    var stopAndDisposeCallCount: Int { lock.withLock { $0.stopAndDisposeCallCount } }
    var startRanOnMainThread: Bool? { lock.withLock { $0.startRanOnMainThread } }
    var renderEnabledDuringStart: Bool? { lock.withLock { $0.renderEnabledDuringStart } }
    var hardwareStartCompletedNs: UInt64? { lock.withLock { $0.hardwareStartCompletedNs } }
    var firstStopEnteredNs: UInt64? { lock.withLock { $0.firstStopEnteredNs } }
    var isStarted: Bool { lock.withLock { $0.started } }

    func readBoundDeviceID() -> AudioObjectID {
        readBackOverride ?? deviceID
    }

    func start(beforeHardwareStart: @Sendable () -> Bool) throws {
        lock.withLock { $0.startAttemptCount += 1 }

        // Mirror CoreAudioOutputUnit.start: synchronous binding query, then UID query,
        // then final validity check immediately before committing to hardware start.
        bindingQueryHook?(self)
        let boundID = readBoundDeviceID()
        guard boundID != AudioObjectID(kAudioObjectUnknown), boundID == deviceID else {
            throw OutputBackendError.startRefusedUnbound(expected: deviceID, actual: boundID)
        }

        uidQueryHook?(self)
        let actualUID = uidReadBackOverride ?? deviceUID
        guard actualUID == requiredUID else {
            throw OutputBackendError.bindingVerificationFailed(
                expected: deviceID,
                actual: boundID,
                uid: actualUID
            )
        }

        guard beforeHardwareStart() else {
            lock.withLock { $0.startCancelledCount += 1 }
            throw OutputBackendError.startCancelled
        }

        let renderEnabled = mic_output_rt_is_render_enabled(rtState.raw)
        lock.withLock { state in
            state.startCallCount += 1
            state.startRanOnMainThread = Thread.isMainThread
            state.renderEnabledDuringStart = renderEnabled
        }
        if let startHook {
            try startHook(self)
        }
        if let startError {
            throw startError
        }
        let startedAtNs = DispatchTime.now().uptimeNanoseconds
        lock.withLock { state in
            state.started = true
            state.hardwareStartCompletedNs = startedAtNs
        }
        onStart?(self)

        if driveRenderCallbacks {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: ioQueue)
            timer.schedule(deadline: .now() + .milliseconds(2), repeating: .milliseconds(10), leeway: .milliseconds(1))
            let rt = self.rtState
            timer.setEventHandler {
                var samples = [Int16](repeating: 0, count: 480 * 2)
                var flags: AudioUnitRenderActionFlags = []
                _ = samples.withUnsafeMutableBufferPointer { buf in
                    mic_output_rt_process_buffer(rt.raw, buf.baseAddress!, 480, &flags)
                }
            }
            lock.withLock { $0.ioTimer = timer }
            timer.resume()
        }
    }

    func stopAndDispose() {
        let stopNs = DispatchTime.now().uptimeNanoseconds
        let timer: DispatchSourceTimer? = lock.withLock { state in
            state.stopAndDisposeCallCount += 1
            if state.firstStopEnteredNs == nil {
                state.firstStopEnteredNs = stopNs
            }
            state.started = false
            let t = state.ioTimer
            state.ioTimer = nil
            return t
        }
        if let timer {
            timer.setEventHandler {}
            timer.cancel()
            ioQueue.sync {}
        }
        onStop?(self)
    }
}

internal final class FakeOutputBackend: OutputBackend, @unchecked Sendable {
    private struct FakeDeviceRegistration: @unchecked Sendable {
        let handle: DeviceListenerRegistration
        let handler: @Sendable (BackendEvent) -> Void
    }

    private struct State: @unchecked Sendable {
        var devices: [AudioDeviceDescriptor] = []
        var systemHandler: (@Sendable (BackendEvent) -> Void)?
        var nextDeviceRegistrationID: UInt64 = 1
        var deviceRegistrations: [DeviceListenerRegistration: FakeDeviceRegistration] = [:]
        var systemListenerInstallCount = 0
        var deviceListenerInstallCount = 0
        var deviceListenerRemoveCount = 0
        var duplicateDeviceListenerRemovalHandles: [DeviceListenerRegistration] = []
        var duplicateDeviceListenerRemovalIDs: [AudioObjectID] = []
        var duplicateDeviceListenerInstallIDs: [AudioObjectID] = []
        var systemListenerAttemptCount = 0
        var deviceListenerAttemptCount = 0
        var systemListenerHook: (@Sendable (Int) throws -> Void)? = nil
        var deviceListenerHook: (@Sendable (AudioObjectID, Int) throws -> Void)? = nil
        var findDeviceMainThreadChecks: [Bool] = []
        var isDeviceAliveCallCount = 0
        var isDeviceAliveHook: (@Sendable (AudioObjectID, Int) -> Void)? = nil
        var isDeviceAliveResultHook: (@Sendable (AudioObjectID, Bool) -> Void)? = nil
        var openUnitMainThreadChecks: [Bool] = []
        var openUnitCallCount = 0
        var activeOpenUnitCalls = 0
        var maxConcurrentOpenUnitCalls = 0
        var openedUnits: [FakeOutputUnit] = []
        var readBackOverride: AudioObjectID? = nil
        var uidReadBackOverride: String? = nil
        var startError: Error? = nil
        var findDeviceCallCount = 0
        var findDeviceHook: (@Sendable (Int) -> Void)? = nil
        var findDeviceResultHook: (@Sendable (AudioDeviceDescriptor?) -> Void)? = nil
        var openHook: (@Sendable (Int) throws -> Void)? = nil
        var bindingQueryHook: (@Sendable (FakeOutputUnit) -> Void)? = nil
        var uidQueryHook: (@Sendable (FakeOutputUnit) -> Void)? = nil
        var startHook: (@Sendable (FakeOutputUnit) throws -> Void)? = nil
        var driveRenderCallbacks = false
        var onUnitStart: (@Sendable (FakeOutputUnit) -> Void)?
        var onUnitStop: (@Sendable (FakeOutputUnit) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func setDevices(_ devices: [AudioDeviceDescriptor]) {
        lock.withLock { $0.devices = devices }
    }

    func currentDevices() -> [AudioDeviceDescriptor] {
        lock.withLock { $0.devices }
    }

    func setReadBackOverride(_ id: AudioObjectID?) {
        lock.withLock { $0.readBackOverride = id }
    }

    func setUIDReadBackOverride(_ uid: String?) {
        lock.withLock { $0.uidReadBackOverride = uid }
    }

    func setStartError(_ error: Error?) {
        lock.withLock { $0.startError = error }
    }

    func setFindDeviceHook(_ hook: (@Sendable (Int) -> Void)?) {
        lock.withLock { $0.findDeviceHook = hook }
    }

    func setFindDeviceResultHook(_ hook: (@Sendable (AudioDeviceDescriptor?) -> Void)?) {
        lock.withLock { $0.findDeviceResultHook = hook }
    }

    func setIsDeviceAliveHook(_ hook: (@Sendable (AudioObjectID, Int) -> Void)?) {
        lock.withLock { $0.isDeviceAliveHook = hook }
    }

    func setIsDeviceAliveResultHook(_ hook: (@Sendable (AudioObjectID, Bool) -> Void)?) {
        lock.withLock { $0.isDeviceAliveResultHook = hook }
    }

    func setBindingQueryHook(_ hook: (@Sendable (FakeOutputUnit) -> Void)?) {
        lock.withLock { $0.bindingQueryHook = hook }
    }

    func setUIDQueryHook(_ hook: (@Sendable (FakeOutputUnit) -> Void)?) {
        lock.withLock { $0.uidQueryHook = hook }
    }

    /// Optional hook executed inside `openUnit` (off the main thread, outside lock) with 1-based call index.
    /// Can block on a semaphore or throw to simulate a macOS permission prompt or open failure.
    func setOpenHook(_ hook: (@Sendable (Int) throws -> Void)?) {
        lock.withLock { $0.openHook = hook }
    }

    /// Optional hook executed inside `FakeOutputUnit.start()` (outside lock).
    /// Can block on a semaphore, delay startup, or throw to simulate a blocking or failing `AudioOutputUnitStart`.
    func setStartHook(_ hook: (@Sendable (FakeOutputUnit) throws -> Void)?) {
        lock.withLock { $0.startHook = hook }
    }

    /// Optional hook executed inside `installSystemListeners` (outside lock) with 1-based attempt index.
    func setSystemListenerHook(_ hook: (@Sendable (Int) throws -> Void)?) {
        lock.withLock { $0.systemListenerHook = hook }
    }

    /// Optional hook executed inside `installDeviceListeners` (outside lock) with `(deviceID, 1-based attempt index)`.
    func setDeviceListenerHook(_ hook: (@Sendable (AudioObjectID, Int) throws -> Void)?) {
        lock.withLock { $0.deviceListenerHook = hook }
    }

    func setDriveRenderCallbacks(_ enabled: Bool) {
        lock.withLock { $0.driveRenderCallbacks = enabled }
    }

    func setUnitLifecycleHooks(
        onStart: (@Sendable (FakeOutputUnit) -> Void)? = nil,
        onStop: (@Sendable (FakeOutputUnit) -> Void)? = nil
    ) {
        lock.withLock { state in
            state.onUnitStart = onStart
            state.onUnitStop = onStop
        }
    }

    var openUnitCallCount: Int { lock.withLock { $0.openUnitCallCount } }
    var maxConcurrentOpenUnitCalls: Int { lock.withLock { $0.maxConcurrentOpenUnitCalls } }
    var openedUnits: [FakeOutputUnit] { lock.withLock { $0.openedUnits } }
    var systemListenerInstallCount: Int { lock.withLock { $0.systemListenerInstallCount } }
    var deviceListenerAttemptCount: Int { lock.withLock { $0.deviceListenerAttemptCount } }
    var deviceListenerInstallCount: Int { lock.withLock { $0.deviceListenerInstallCount } }
    var deviceListenerRemoveCount: Int { lock.withLock { $0.deviceListenerRemoveCount } }
    var duplicateDeviceListenerRemovalHandles: [DeviceListenerRegistration] { lock.withLock { $0.duplicateDeviceListenerRemovalHandles } }
    var duplicateDeviceListenerRemovalIDs: [AudioObjectID] { lock.withLock { $0.duplicateDeviceListenerRemovalIDs } }
    var duplicateDeviceListenerInstallIDs: [AudioObjectID] { lock.withLock { $0.duplicateDeviceListenerInstallIDs } }
    var isDeviceAliveCallCount: Int { lock.withLock { $0.isDeviceAliveCallCount } }
    var hasActiveSystemListeners: Bool { lock.withLock { $0.systemHandler != nil } }
    var activeDeviceListenerRegistrationCount: Int { lock.withLock { $0.deviceRegistrations.count } }
    var activeDeviceListenerIDs: Set<AudioObjectID> { lock.withLock { Set($0.deviceRegistrations.values.map(\.handle.deviceID)) } }
    var findDeviceMainThreadChecks: [Bool] { lock.withLock { $0.findDeviceMainThreadChecks } }
    var openUnitMainThreadChecks: [Bool] { lock.withLock { $0.openUnitMainThreadChecks } }

    @discardableResult
    func emitSystemEvent(
        _ event: BackendEvent,
        willDeliver: (() -> Void)? = nil
    ) -> Bool {
        let handler = lock.withLock { $0.systemHandler }
        guard let handler else { return false }
        willDeliver?()
        handler(event)
        return true
    }

    @discardableResult
    func emitDeviceEvent(_ event: BackendEvent, deviceID: AudioObjectID) -> Int {
        let handlers = lock.withLock { state in
            state.deviceRegistrations.values
                .filter { $0.handle.deviceID == deviceID }
                .map(\.handler)
        }
        for handler in handlers {
            handler(event)
        }
        return handlers.count
    }

    // MARK: - OutputBackend

    func findDevice(exactUID: String) -> AudioDeviceDescriptor? {
        let isMain = Thread.isMainThread
        let (callIndex, hook, resultHook) = lock.withLock { state -> (Int, (@Sendable (Int) -> Void)?, (@Sendable (AudioDeviceDescriptor?) -> Void)?) in
            state.findDeviceMainThreadChecks.append(isMain)
            state.findDeviceCallCount += 1
            return (state.findDeviceCallCount, state.findDeviceHook, state.findDeviceResultHook)
        }
        hook?(callIndex)
        let result = lock.withLock { state in
            state.devices.first { $0.uid == exactUID }
        }
        resultHook?(result)
        return result
    }

    func isDeviceAlive(deviceID: AudioObjectID) -> Bool {
        let (callIndex, hook, resultHook) = lock.withLock { state -> (Int, (@Sendable (AudioObjectID, Int) -> Void)?, (@Sendable (AudioObjectID, Bool) -> Void)?) in
            state.isDeviceAliveCallCount += 1
            return (state.isDeviceAliveCallCount, state.isDeviceAliveHook, state.isDeviceAliveResultHook)
        }
        hook?(deviceID, callIndex)
        let alive = lock.withLock { state in
            state.devices.first { $0.deviceID == deviceID }?.isAlive ?? false
        }
        resultHook?(deviceID, alive)
        return alive
    }

    func openUnit(
        for device: AudioDeviceDescriptor,
        requiredUID: String,
        clientFormat: PCMFormat,
        rtState: SendableRTStateRef
    ) throws -> any OutputUnitHandle {
        let isMain = Thread.isMainThread
        struct OpenConfig: @unchecked Sendable {
            let callIndex: Int
            let readBackOverride: AudioObjectID?
            let uidReadBackOverride: String?
            let startError: Error?
            let openHook: (@Sendable (Int) throws -> Void)?
            let bindingQueryHook: (@Sendable (FakeOutputUnit) -> Void)?
            let uidQueryHook: (@Sendable (FakeOutputUnit) -> Void)?
            let startHook: (@Sendable (FakeOutputUnit) throws -> Void)?
            let driveRenderCallbacks: Bool
            let onUnitStart: (@Sendable (FakeOutputUnit) -> Void)?
            let onUnitStop: (@Sendable (FakeOutputUnit) -> Void)?
        }
        let config = lock.withLock { state -> OpenConfig in
            state.openUnitCallCount += 1
            let callIndex = state.openUnitCallCount
            state.activeOpenUnitCalls += 1
            if state.activeOpenUnitCalls > state.maxConcurrentOpenUnitCalls {
                state.maxConcurrentOpenUnitCalls = state.activeOpenUnitCalls
            }
            state.openUnitMainThreadChecks.append(isMain)
            return OpenConfig(
                callIndex: callIndex,
                readBackOverride: state.readBackOverride,
                uidReadBackOverride: state.uidReadBackOverride,
                startError: state.startError,
                openHook: state.openHook,
                bindingQueryHook: state.bindingQueryHook,
                uidQueryHook: state.uidQueryHook,
                startHook: state.startHook,
                driveRenderCallbacks: state.driveRenderCallbacks,
                onUnitStart: state.onUnitStart,
                onUnitStop: state.onUnitStop
            )
        }
        defer {
            lock.withLock { $0.activeOpenUnitCalls -= 1 }
        }

        if let openHook = config.openHook {
            try openHook(config.callIndex)
        }

        guard device.uid == requiredUID else {
            throw OutputBackendError.deviceNotFound(uid: requiredUID)
        }
        guard device.isAlive else {
            throw OutputBackendError.deviceNotAlive(uid: requiredUID)
        }
        guard device.outputChannels >= 2 else {
            throw OutputBackendError.insufficientOutputChannels(found: device.outputChannels, required: 2)
        }
        guard device.sampleRate > 0, device.streamFormatValid else {
            throw OutputBackendError.invalidStreamFormat("invalid fake stream format")
        }

        let unit = FakeOutputUnit(
            descriptor: device,
            requiredUID: requiredUID,
            clientFormat: clientFormat,
            rtState: rtState,
            readBackOverride: config.readBackOverride,
            uidReadBackOverride: config.uidReadBackOverride,
            startError: config.startError,
            bindingQueryHook: config.bindingQueryHook,
            uidQueryHook: config.uidQueryHook,
            startHook: config.startHook,
            driveRenderCallbacks: config.driveRenderCallbacks,
            onStart: config.onUnitStart,
            onStop: config.onUnitStop
        )
        lock.withLock { $0.openedUnits.append(unit) }
        return unit
    }

    func installSystemListeners(handler: @escaping @Sendable (BackendEvent) -> Void) throws {
        let (attempt, hook) = lock.withLock { state -> (Int, (@Sendable (Int) throws -> Void)?) in
            state.systemHandler = nil
            state.systemListenerAttemptCount += 1
            return (state.systemListenerAttemptCount, state.systemListenerHook)
        }
        if let hook {
            try hook(attempt)
        }
        lock.withLock { state in
            state.systemHandler = handler
            state.systemListenerInstallCount += 1
        }
    }

    func removeSystemListeners() {
        lock.withLock { state in
            state.systemHandler = nil
        }
    }

    func installDeviceListeners(
        deviceID: AudioObjectID,
        serviceGeneration: UInt64,
        handler: @escaping @Sendable (BackendEvent) -> Void
    ) throws -> DeviceListenerRegistration {
        let (attempt, hook) = lock.withLock { state -> (Int, (@Sendable (AudioObjectID, Int) throws -> Void)?) in
            state.deviceListenerAttemptCount += 1
            return (state.deviceListenerAttemptCount, state.deviceListenerHook)
        }
        if let hook {
            try hook(deviceID, attempt)
        }
        return lock.withLock { state in
            if state.deviceRegistrations.values.contains(where: {
                $0.handle.deviceID == deviceID && $0.handle.serviceGeneration == serviceGeneration
            }) {
                state.duplicateDeviceListenerInstallIDs.append(deviceID)
            }
            let id = state.nextDeviceRegistrationID
            state.nextDeviceRegistrationID &+= 1
            if state.nextDeviceRegistrationID == 0 {
                state.nextDeviceRegistrationID = 1
            }
            let registration = DeviceListenerRegistration(
                id: id,
                deviceID: deviceID,
                serviceGeneration: serviceGeneration
            )
            state.deviceRegistrations[registration] = FakeDeviceRegistration(
                handle: registration,
                handler: handler
            )
            state.deviceListenerInstallCount += 1
            return registration
        }
    }

    func removeDeviceListeners(_ registration: DeviceListenerRegistration) {
        lock.withLock { state in
            state.deviceListenerRemoveCount += 1
            let removed = state.deviceRegistrations.removeValue(forKey: registration)
            if removed == nil {
                state.duplicateDeviceListenerRemovalHandles.append(registration)
                state.duplicateDeviceListenerRemovalIDs.append(registration.deviceID)
            }
        }
    }
}

internal struct StateObservation: Equatable, Sendable {
    let token: UInt64
    let state: OutputState
}

internal func makeBlackHoleDescriptor(
    id: AudioObjectID = 100,
    uid: String = BlackHoleOutput.requiredDeviceUID,
    isAlive: Bool = true,
    outputChannels: Int = 2,
    sampleRate: Double = 48_000,
    streamFormatValid: Bool = true,
    bufferFrameSize: UInt32 = 512,
    deviceLatencyFrames: UInt32 = 64,
    safetyOffsetFrames: UInt32 = 32,
    streamLatencyFrames: UInt32 = 16
) -> AudioDeviceDescriptor {
    AudioDeviceDescriptor(
        deviceID: id,
        uid: uid,
        isAlive: isAlive,
        outputChannels: outputChannels,
        sampleRate: sampleRate,
        streamFormatValid: streamFormatValid,
        bufferFrameSize: bufferFrameSize,
        deviceLatencyFrames: deviceLatencyFrames,
        safetyOffsetFrames: safetyOffsetFrames,
        streamLatencyFrames: streamLatencyFrames
    )
}

internal var isCIEnvironment: Bool {
    ProcessInfo.processInfo.environment["CI"]?.lowercased() == "true"
}

internal func waitUntil(
    timeout: TimeInterval = 10.0,
    pollIntervalMs: UInt32 = 5,
    condition: () -> Bool
) -> Bool {
    let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout) * 1_000_000_000.0)
    while DispatchTime.now().uptimeNanoseconds < deadlineNs {
        if condition() { return true }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(Double(pollIntervalMs) / 1000.0))
    }
    return condition()
}

final class BlackHoleOutputTests: XCTestCase {
    func testConformsToMicLinkCoreLoopbackOutputAndClientFormat() {
        let backend = FakeOutputBackend()
        let concrete = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let output: any LoopbackOutput = concrete
        XCTAssertEqual(BlackHoleOutput.requiredDeviceUID, "BlackHole2ch_UID")
        XCTAssertEqual(BlackHoleOutput.clientFormat, PCMFormat(sampleRate: 48_000, channels: 2))
        XCTAssertEqual(concrete.state, .stopped)
        XCTAssertEqual(concrete.timing.format, PCMFormat(sampleRate: 48_000, channels: 2))
        XCTAssertEqual(output.levelDBFS, -120.0, accuracy: 0.01)
    }

    func testExactUIDOnlyRejectsLookalikeDevicesReportsMissingWithoutRetryTimerAndDrainsPull() {
        let backend = FakeOutputBackend()
        backend.setDevices([
            makeBlackHoleDescriptor(id: 10, uid: "BlackHole 2ch"),
            makeBlackHoleDescriptor(id: 11, uid: "BlackHole16ch_UID"),
            makeBlackHoleDescriptor(id: 12, uid: "com.existential.BlackHole2ch_UID"),
        ])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let pullCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let observedFormats = OSAllocatedUnfairLock<[PCMFormat]>(initialState: [])

        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }

        output.replacePull { samples, frames, format in
            pullCount.withLock { $0 += 1 }
            observedFormats.withLock { formats in
                if formats.count < 5 { formats.append(format) }
            }
            for i in 0..<(frames * format.channels) {
                samples[i] = 1000
            }
        }

        output.setRunning(true, token: 1)

        XCTAssertTrue(waitUntil {
            observations.withLock { $0 == [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ] }
        })
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(backend.openUnitCallCount, 0, "Must never open any device other than exact BlackHole2ch_UID")
        XCTAssertTrue(waitUntil { pullCount.withLock { $0 >= 5 } }, "Drain timer must keep advancing pull")

        // Verify the package does NOT run an overlapping retry timer of its own.
        let findChecksAfterMissing = backend.findDeviceMainThreadChecks.count
        usleep(120_000)
        XCTAssertEqual(backend.findDeviceMainThreadChecks.count, findChecksAfterMissing)
        XCTAssertEqual(backend.openUnitCallCount, 0)

        let formats = observedFormats.withLock { $0 }
        XCTAssertFalse(formats.isEmpty)
        XCTAssertTrue(formats.allSatisfy { $0 == PCMFormat(sampleRate: 48_000, channels: 2) })

        output.replacePull(nil)
        let countAfterDetach = pullCount.withLock { $0 }
        usleep(50_000)
        XCTAssertEqual(pullCount.withLock { $0 }, countAfterDetach, "Drain timer must stop when pull is detached")

        output.stopAndWait(token: 2)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertTrue(waitUntil {
            observations.withLock { $0.last == StateObservation(token: 2, state: .stopped) }
        })
    }

    @MainActor
    func testDeviceOpeningRunsOffMainThreadAndOnStateReportsTokenInOrder() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let receivedStates = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])

        output.onState = { token, state in
            receivedStates.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
        }

        XCTAssertTrue(Thread.isMainThread)
        output.setRunning(true, token: 7)

        XCTAssertTrue(waitUntil { output.state == .running })

        // Verify Core Audio discovery, unit open, and unit start all happened OFF the main thread.
        XCTAssertFalse(backend.findDeviceMainThreadChecks.isEmpty)
        XCTAssertTrue(backend.findDeviceMainThreadChecks.allSatisfy { $0 == false })
        XCTAssertFalse(backend.openUnitMainThreadChecks.isEmpty)
        XCTAssertTrue(backend.openUnitMainThreadChecks.allSatisfy { $0 == false })
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertEqual(backend.openedUnits[0].startRanOnMainThread, false)
        XCTAssertEqual(backend.openedUnits[0].renderEnabledDuringStart, false)

        // Verify onState notifications ran in order with exact token.
        XCTAssertTrue(waitUntil {
            receivedStates.withLock { $0.count >= 2 }
        })
        XCTAssertEqual(
            receivedStates.withLock { $0 },
            [
                StateObservation(token: 7, state: .starting),
                StateObservation(token: 7, state: .running),
            ]
        )

        let events = streamEvents.withLock { $0 }
        XCTAssertEqual(events.count, 1)
        if case .willStart(let timing, let onDevice) = events[0] {
            XCTAssertTrue(onDevice)
            XCTAssertEqual(timing.format, PCMFormat(sampleRate: 48_000, channels: 2))
            XCTAssertEqual(timing.ioBufferSeconds, 512.0 / 48_000.0, accuracy: 1e-6)
            XCTAssertEqual(timing.latencySeconds, 112.0 / 48_000.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected .willStart(..., onDevice: true), got \(events[0])")
        }

        output.stopAndWait(token: 8)
        XCTAssertTrue(waitUntil {
            receivedStates.withLock { $0.last == StateObservation(token: 8, state: .stopped) }
        })
        XCTAssertEqual(streamEvents.withLock { $0.last }, .willStop)
    }

    func testNeverStartsUnboundUnitWhenReadBackMismatches() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])
        backend.setReadBackOverride(AudioObjectID(kAudioObjectUnknown))

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let drainPulls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.replacePull { _, _, _ in
            drainPulls.withLock { $0 += 1 }
        }

        output.setRunning(true, token: 1)

        XCTAssertTrue(waitUntil {
            if case .failed = output.state { return true }
            return false
        })

        // Every opened unit MUST have been disposed without ever calling start(), and no retry loop should spin.
        usleep(80_000)
        let units = backend.openedUnits
        XCTAssertEqual(units.count, 1)
        XCTAssertEqual(units[0].startCallCount, 0, "Must NEVER start an unbound AUHAL unit")
        XCTAssertGreaterThanOrEqual(units[0].stopAndDisposeCallCount, 1)

        XCTAssertTrue(waitUntil { drainPulls.withLock { $0 >= 3 } })

        output.replacePull(nil)
        output.stopAndWait(token: 2)
    }

    func testRejectsDeviceWithFewerThanTwoOutputChannels() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, outputChannels: 1)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.setRunning(true, token: 1)

        XCTAssertTrue(waitUntil {
            if case .failed(let msg) = output.state {
                return msg.contains("output channels")
            }
            return false
        })
        XCTAssertTrue(backend.openedUnits.isEmpty)
        output.stopAndWait(token: 2)
    }

    // Waits for fake-backend start completion + corresponding .running observation
    // for each rebuilt unit (even with a deliberate delay inside unit.start()).
    func testLiveRateChangeRebuildsAcross44_1_48_And96kHzWithStreamEventOrdering() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000, bufferFrameSize: 512)])

        let trace = OSAllocatedUnfairLock<[String]>(initialState: [])
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let startedRates = OSAllocatedUnfairLock<[Int]>(initialState: [])

        // Deliberate startup latency so any test waiting on pre-start metadata would race and fail.
        backend.setStartHook { _ in
            usleep(15_000)
        }
        backend.setUnitLifecycleHooks(
            onStart: { unit in
                let rate = Int(unit.deviceSampleRate)
                trace.withLock { $0.append("unitStart:\(rate)") }
                startedRates.withLock { $0.append(rate) }
            },
            onStop: { unit in
                trace.withLock { $0.append("unitStop:\(Int(unit.deviceSampleRate))") }
            }
        )

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.onStreamEvent = { event in
            switch event {
            case .willStop:
                trace.withLock { $0.append("willStop") }
            case .willStart(let timing, let onDevice):
                let rate = Int((512.0 / timing.ioBufferSeconds).rounded())
                XCTAssertFalse(
                    mic_output_rt_is_render_enabled(output.testingRTState),
                    "Device rendering must stay gated off until .willStart finishes"
                )
                trace.withLock { $0.append("willStart:dev=\(onDevice):rate=\(rate)") }
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil {
            startedRates.withLock { $0 == [48_000] }
                && observations.withLock { $0 == [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .running),
                ] }
        })
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 48_000)
        XCTAssertEqual(output.metricsSnapshot().rebuildCount, 0)
        XCTAssertTrue(mic_output_rt_is_render_enabled(output.testingRTState))

        // Live change to 44.1 kHz.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 44_100, bufferFrameSize: 512)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)

        XCTAssertTrue(waitUntil {
            startedRates.withLock { $0 == [48_000, 44_100] }
                && observations.withLock { $0 == [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .running),
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .running),
                ] }
        })
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 44_100)
        XCTAssertEqual(output.metricsSnapshot().rebuildCount, 1)
        XCTAssertEqual(output.timing.format, PCMFormat(sampleRate: 48_000, channels: 2))
        XCTAssertEqual(output.timing.ioBufferSeconds, 512.0 / 44_100.0, accuracy: 1e-6)

        // Live change to 96 kHz.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000, bufferFrameSize: 512)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)

        XCTAssertTrue(waitUntil {
            startedRates.withLock { $0 == [48_000, 44_100, 96_000] }
                && observations.withLock { $0 == [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .running),
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .running),
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .running),
                ] }
        })
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(output.metricsSnapshot().rebuildCount, 2)
        XCTAssertEqual(output.timing.format, PCMFormat(sampleRate: 48_000, channels: 2))
        XCTAssertEqual(output.timing.ioBufferSeconds, 512.0 / 96_000.0, accuracy: 1e-6)

        output.stopAndWait(token: 2)
        XCTAssertTrue(waitUntil {
            observations.withLock { $0.last == StateObservation(token: 2, state: .stopped) }
        })

        // Every unit started with render gated off, then .willStart completed before enabling rendering,
        // and every prior unitStop + .willStop completed strictly before the next unit started.
        XCTAssertEqual(backend.openedUnits.count, 3)
        XCTAssertTrue(backend.openedUnits.allSatisfy { $0.renderEnabledDuringStart == false })
        XCTAssertEqual(
            trace.withLock { $0 },
            [
                "unitStart:48000",
                "willStart:dev=true:rate=48000",
                "unitStop:48000",
                "willStop",
                "unitStart:44100",
                "willStart:dev=true:rate=44100",
                "unitStop:44100",
                "willStop",
                "unitStart:96000",
                "willStart:dev=true:rate=96000",
                "unitStop:96000",
                "willStop",
            ]
        )
    }

    func testDeviceRemovalAndReturnReportsLossAndReturnWithoutInternalRetryTimer() {
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let deviceReturnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
        }
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.onDeviceReturned = {
            deviceReturnedCount.withLock { $0 += 1 }
        }

        // Start running FIRST, then attach pull (mirrors receiver committing Answer before routing link).
        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .running && output.metricsSnapshot().boundDeviceID == 100 })

        output.replacePull { samples, frames, format in
            for i in 0..<(frames * format.channels) { samples[i] = 500 }
        }
        XCTAssertTrue(waitUntil { output.metricsSnapshot().callbackCount >= 3 })

        // Remove BlackHole 2ch.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false)])
        backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)

        XCTAssertTrue(waitUntil {
            observations.withLock { $0.last == StateObservation(token: 1, state: .deviceMissing) }
        })
        let ioCountAtLoss = output.metricsSnapshot().callbackCount
        XCTAssertTrue(waitUntil { output.metricsSnapshot().drainCallbackCount >= 5 })
        XCTAssertEqual(output.metricsSnapshot().callbackCount, ioCountAtLoss)

        // Package must NOT retry on its own (receiver machine owns the retry timer).
        usleep(120_000)
        XCTAssertEqual(backend.openUnitCallCount, 1)
        XCTAssertEqual(deviceReturnedCount.withLock { $0 }, 0)

        // Return BlackHole 2ch on a brand new AudioObjectID (200).
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)

        // Package notices return and notifies caller, without starting an unauthorized open.
        XCTAssertTrue(waitUntil { deviceReturnedCount.withLock { $0 } == 1 })
        usleep(50_000)
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // Unrelated device list churn with identical BlackHole descriptor must not spam onDeviceReturned.
        backend.emitSystemEvent(.deviceListChanged)
        usleep(40_000)
        XCTAssertEqual(deviceReturnedCount.withLock { $0 }, 1)

        // Receiver responds to deviceReturned with the next token.
        output.setRunning(true, token: 2)

        XCTAssertTrue(waitUntil {
            output.state == .running && output.metricsSnapshot().boundDeviceID == 200
        })

        let drainCountAtReturn = output.metricsSnapshot().drainCallbackCount
        XCTAssertTrue(waitUntil { output.metricsSnapshot().callbackCount >= ioCountAtLoss + 3 })
        XCTAssertEqual(output.metricsSnapshot().drainCallbackCount, drainCountAtReturn)

        output.replacePull(nil)
        output.stopAndWait(token: 3)

        let events = streamEvents.withLock { $0 }
        XCTAssertEqual(events.count, 6)
        if case .willStart(_, let onDevice) = events[0] { XCTAssertTrue(onDevice) } else { XCTFail() }
        XCTAssertEqual(events[1], .willStop)
        if case .willStart(_, let onDevice) = events[2] { XCTAssertFalse(onDevice) } else { XCTFail() }
        XCTAssertEqual(events[3], .willStop)
        if case .willStart(_, let onDevice) = events[4] { XCTAssertTrue(onDevice) } else { XCTFail() }
        XCTAssertEqual(events[5], .willStop)
    }

    func testSurvivesCoreAudioDaemonRestartReinstallsListenersAndReportsReturn() {
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let eventsTrace = OSAllocatedUnfairLock<[String]>(initialState: [])
        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            eventsTrace.withLock { $0.append("state:\(token):\(state)") }
        }
        output.onDeviceReturned = {
            eventsTrace.withLock { $0.append("deviceReturned") }
        }
        output.replacePull { samples, frames, format in
            for i in 0..<(frames * format.channels) { samples[i] = 250 }
        }

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .running && output.metricsSnapshot().boundDeviceID == 100 })
        XCTAssertEqual(backend.systemListenerInstallCount, 1)

        // Simulate coreaudiod restart: devices vanish momentarily, serviceRestarted fires.
        backend.setDevices([])
        backend.emitSystemEvent(.audioServiceRestarted)

        XCTAssertTrue(waitUntil { output.state == .deviceMissing })
        XCTAssertEqual(backend.systemListenerInstallCount, 2, "System listeners must be reinstalled after daemon restart")
        XCTAssertTrue(waitUntil { output.metricsSnapshot().drainCallbackCount >= 3 })

        // BlackHole loads into the new coreaudiod instance and deviceListChanged fires.
        backend.setDevices([makeBlackHoleDescriptor(id: 300, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)

        XCTAssertTrue(waitUntil {
            eventsTrace.withLock { $0.contains("deviceReturned") }
        })

        // Receiver issues a fresh token to open on the restarted audio service.
        output.setRunning(true, token: 2)
        XCTAssertTrue(waitUntil {
            output.state == .running && output.metricsSnapshot().boundDeviceID == 300
        })
        XCTAssertGreaterThanOrEqual(output.metricsSnapshot().rebuildCount, 1)

        // Second restart where BlackHole is ALREADY registered on the restarted daemon:
        // must report deviceMissing FIRST, then deviceReturned in strict order.
        eventsTrace.withLock { $0.removeAll() }
        backend.setDevices([makeBlackHoleDescriptor(id: 400, sampleRate: 48_000)])
        backend.emitSystemEvent(.audioServiceRestarted)

        XCTAssertTrue(waitUntil {
            eventsTrace.withLock { $0 == ["state:2:deviceMissing", "deviceReturned"] }
        })

        output.replacePull(nil)
        output.stopAndWait(token: 3)
    }

    func testBlockingOpenStaysStartingDrainsPullAndStopReturnsImmediatelyAndWins() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let openEntered = DispatchSemaphore(value: 0)
        let allowOpenReturn = DispatchSemaphore(value: 0)
        backend.setOpenHook { _ in
            openEntered.signal()
            allowOpenReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let pull1Count = OSAllocatedUnfairLock<Int>(initialState: 0)
        let pull2Count = OSAllocatedUnfairLock<Int>(initialState: 0)

        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
        }

        output.replacePull { samples, frames, format in
            pull1Count.withLock { $0 += 1 }
            for i in 0..<(frames * format.channels) { samples[i] = 1000 }
        }

        output.setRunning(true, token: 1)

        // Confirm openUnit is actively blocked inside the backend (simulating unanswered TCC prompt).
        XCTAssertEqual(openEntered.wait(timeout: .now() + 10), .success)

        // 1. State stays .starting while blocked.
        XCTAssertEqual(output.state, .starting)
        XCTAssertTrue(waitUntil {
            observations.withLock { $0 == [StateObservation(token: 1, state: .starting)] }
        })

        // 2. Pull keeps draining on the 10 ms timer while openUnit blocks.
        XCTAssertTrue(waitUntil {
            pull1Count.withLock { $0 >= 5 } && output.metricsSnapshot().drainCallbackCount >= 5
        })
        XCTAssertGreaterThanOrEqual(output.metricsSnapshot().drainCallbackCount, 5)
        XCTAssertEqual(output.state, .starting)

        // 3. Nothing else hangs while openUnit blocks: queries and replacePull return promptly.
        let replaceStartNs = DispatchTime.now().uptimeNanoseconds
        output.replacePull { samples, frames, format in
            pull2Count.withLock { $0 += 1 }
            for i in 0..<(frames * format.channels) { samples[i] = 2000 }
        }
        let replaceElapsedS = Double(DispatchTime.now().uptimeNanoseconds - replaceStartNs) / 1_000_000_000.0
        XCTAssertLessThan(replaceElapsedS, isCIEnvironment ? 5.0 : 0.25, "replacePull must not hang while openUnit is blocked (elapsed: \(replaceElapsedS)s)")
        XCTAssertTrue(waitUntil { pull2Count.withLock { $0 >= 3 } })
        _ = output.levelDBFS
        _ = output.metricsSnapshot()

        // 4. setRunning(false) returns at once and updates state to .stopped immediately while open is still blocked.
        let stopStartNs = DispatchTime.now().uptimeNanoseconds
        output.setRunning(false, token: 2)
        let stopElapsedS = Double(DispatchTime.now().uptimeNanoseconds - stopStartNs) / 1_000_000_000.0
        XCTAssertLessThan(stopElapsedS, isCIEnvironment ? 5.0 : 0.05, "setRunning(false) must return immediately (elapsed: \(stopElapsedS)s)")
        XCTAssertEqual(output.state, .stopped)
        XCTAssertTrue(waitUntil {
            observations.withLock { $0 == [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 2, state: .stopped),
            ] }
        })

        // 5. Release the blocked openUnit: stop MUST win (unit disposed, never started, no stale running state).
        allowOpenReturn.signal()

        XCTAssertTrue(waitUntil {
            backend.openedUnits.count == 1 && backend.openedUnits[0].stopAndDisposeCallCount >= 1
        })
        usleep(60_000)

        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0, "Stale completion must never start a stopped device")
        XCTAssertEqual(output.state, .stopped)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 2, state: .stopped),
            ]
        )
        let deviceWillStarts = streamEvents.withLock { events in
            events.filter {
                if case .willStart(_, let onDevice) = $0 { return onDevice }
                return false
            }
        }
        XCTAssertTrue(deviceWillStarts.isEmpty, "Must never emit device willStart for a stale cancelled open")

        // Detaching pull cleanly cancels drain.
        output.replacePull(nil)
        let finalPull2 = pull2Count.withLock { $0 }
        usleep(50_000)
        XCTAssertEqual(pull2Count.withLock { $0 }, finalPull2)
    }

    func testBlockingOpenNoOverlappingOpensWhenStoppedAndRestarted() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let firstEntered = DispatchSemaphore(value: 0)
        let allowFirstReturn = DispatchSemaphore(value: 0)
        backend.setOpenHook { callIndex in
            if callIndex == 1 {
                firstEntered.signal()
                allowFirstReturn.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 10), .success)

        // Stop, then restart while open #1 is STILL blocked.
        output.setRunning(false, token: 2)
        output.setRunning(true, token: 3)

        XCTAssertEqual(output.state, .starting)
        usleep(80_000)
        // Must NOT start a second overlapping open while open #1 is still in flight.
        XCTAssertEqual(backend.openUnitCallCount, 1)
        XCTAssertEqual(backend.maxConcurrentOpenUnitCalls, 1)

        // Release open #1: unit #1 must be disposed without starting, then open #2 runs for token 3.
        allowFirstReturn.signal()

        XCTAssertTrue(waitUntil {
            output.state == .running && backend.openedUnits.count == 2
        })
        XCTAssertEqual(backend.maxConcurrentOpenUnitCalls, 1, "Open calls must never overlap")
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertEqual(backend.openedUnits[1].startCallCount, 1)

        XCTAssertTrue(waitUntil {
            observations.withLock { $0.last == StateObservation(token: 3, state: .running) }
        })
        // Token 1 must NEVER have emitted .running.
        XCTAssertFalse(observations.withLock { $0.contains(StateObservation(token: 1, state: .running)) })

        output.stopAndWait(token: 4)
    }

    func testBlockingOpenErrorAfterStopIsDiscardedSilently() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let openEntered = DispatchSemaphore(value: 0)
        let allowOpenReturn = DispatchSemaphore(value: 0)
        backend.setOpenHook { _ in
            openEntered.signal()
            allowOpenReturn.wait()
            throw OutputBackendError.initializeFailed(-50)
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(openEntered.wait(timeout: .now() + 10), .success)

        output.setRunning(false, token: 2)
        XCTAssertEqual(output.state, .stopped)

        allowOpenReturn.signal()
        usleep(80_000)

        XCTAssertEqual(output.state, .stopped)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 2, state: .stopped),
            ]
        )
    }

    func testDeinitDoesNotHangWhileOpenIsBlockedAndDisposesLateUnit() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let openEntered = DispatchSemaphore(value: 0)
        let allowOpenReturn = DispatchSemaphore(value: 0)
        backend.setOpenHook { _ in
            openEntered.signal()
            allowOpenReturn.wait()
        }

        let deinitCompleted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
                output.replacePull { _, _, _ in }
                output.setRunning(true, token: 1)
                _ = openEntered.wait(timeout: .now() + 10)
                // `output` drops out of scope while openUnit is still blocked!
            }
            deinitCompleted.signal()
        }

        XCTAssertEqual(
            deinitCompleted.wait(timeout: .now() + 10.0),
            .success,
            "BlackHoleOutput.deinit must not hang when openUnit is blocked"
        )

        // Now unblock openUnit: orphaned unit must be disposed cleanly without starting.
        allowOpenReturn.signal()
        XCTAssertTrue(waitUntil {
            backend.openedUnits.count == 1 && backend.openedUnits[0].stopAndDisposeCallCount >= 1
        })
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0)
    }

    func testDeinitDoesNotHangWhileUnitStartIsBlockedAndDisposesLateUnit() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let startEntered = DispatchSemaphore(value: 0)
        let allowStartReturn = DispatchSemaphore(value: 0)
        backend.setStartHook { _ in
            startEntered.signal()
            allowStartReturn.wait()
        }

        let deinitCompleted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
                output.replacePull { _, _, _ in }
                output.setRunning(true, token: 1)
                _ = startEntered.wait(timeout: .now() + 10)
                // `output` drops out of scope while unit.start() is blocked!
            }
            deinitCompleted.signal()
        }

        XCTAssertEqual(
            deinitCompleted.wait(timeout: .now() + 10.0),
            .success,
            "BlackHoleOutput.deinit must not hang when unit.start() is blocked"
        )

        allowStartReturn.signal()
        XCTAssertTrue(waitUntil {
            backend.openedUnits.count == 1
                && backend.openedUnits[0].stopAndDisposeCallCount >= 1
                && !backend.openedUnits[0].isStarted
                && backend.activeDeviceListenerIDs.isEmpty
                && !backend.hasActiveSystemListeners
        })
    }

    func testTokensSerializedStaleCommandsIgnoredAndAlreadyRunningKeepsUnit() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }

        output.setRunning(true, token: 5)
        XCTAssertTrue(waitUntil { output.state == .running })
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // Stale or repeated tokens must be ignored.
        output.setRunning(false, token: 4)
        output.setRunning(false, token: 5)
        usleep(50_000)
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(backend.openedUnits[0].stopAndDisposeCallCount, 0)

        // Newer start token while already running keeps the same unit uninterrupted.
        output.setRunning(true, token: 6)
        XCTAssertTrue(waitUntil {
            observations.withLock { $0.last == StateObservation(token: 6, state: .running) }
        })
        XCTAssertEqual(backend.openUnitCallCount, 1)
        XCTAssertEqual(backend.openedUnits[0].stopAndDisposeCallCount, 0)

        // Newer stop token stops cleanly.
        output.stopAndWait(token: 7)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
    }

    func testReplacePullArmsDrainWhenNotRunningCancelsBeforeDetachAndLeavesRunningDeviceAlive() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let pullCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
        }

        // Attaching pull while stopped arms drain.
        output.replacePull { _, _, _ in
            pullCalls.withLock { $0 += 1 }
        }
        XCTAssertTrue(waitUntil { pullCalls.withLock { $0 >= 3 } })
        XCTAssertEqual(streamEvents.withLock { $0.count }, 1)
        if case .willStart(_, let onDevice) = streamEvents.withLock({ $0[0] }) {
            XCTAssertFalse(onDevice)
        } else {
            XCTFail("Expected drain .willStart")
        }

        // Detaching pull via explicit synchronous standalone drain teardown cancels & quiesces drain before returning.
        output.detachPullAndWait()
        let callsAfterDetach = pullCalls.withLock { $0 }
        usleep(50_000)
        XCTAssertEqual(pullCalls.withLock { $0 }, callsAfterDetach)
        XCTAssertEqual(streamEvents.withLock { $0.last }, .willStop)

        // Start running on device, attach pull, then detach pull: device stays running across grace interval.
        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .running })

        output.replacePull { _, _, _ in }
        output.replacePull(nil)
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(backend.openedUnits[0].stopAndDisposeCallCount, 0)

        output.stopAndWait(token: 2)
        XCTAssertEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
    }

    func testReplacePullThroughBlackHoleOutputQuiescesBeforeReturning() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let entered = DispatchSemaphore(value: 0)
        let allowExit = DispatchSemaphore(value: 0)
        let oldPullRetired = OSAllocatedUnfairLock<Bool>(initialState: false)
        let postRetirementHits = OSAllocatedUnfairLock<Int>(initialState: 0)

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .running })

        output.replacePull { _, _, _ in
            if oldPullRetired.withLock({ $0 }) {
                postRetirementHits.withLock { $0 += 1 }
            }
            entered.signal()
            allowExit.wait()
        }

        let rt = SendableRTStateRef(raw: output.testingRTState)
        let renderDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            var buf = [Int16](repeating: 0, count: 480 * 2)
            _ = buf.withUnsafeMutableBufferPointer { b in
                mic_output_rt_process_buffer(rt.raw, b.baseAddress!, 480, nil)
            }
            renderDone.signal()
        }

        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)

        let replaceReturned = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            output.replacePull(nil)
            oldPullRetired.withLock { $0 = true }
            replaceReturned.signal()
        }

        XCTAssertEqual(replaceReturned.wait(timeout: .now() + .milliseconds(80)), .timedOut)
        allowExit.signal()
        XCTAssertEqual(renderDone.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(replaceReturned.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(postRetirementHits.withLock { $0 }, 0)

        output.stopAndWait(token: 2)
    }

    func testRapidStartStopStartCleansUpAndRestartsCleanly() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .running })

        output.setRunning(false, token: 2)
        output.setRunning(true, token: 3)

        XCTAssertTrue(waitUntil {
            backend.openedUnits.count == 2 && backend.openedUnits[0].stopAndDisposeCallCount >= 1
        })
        XCTAssertTrue(waitUntil { output.state == .running })

        output.stopAndWait(token: 4)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[1].stopAndDisposeCallCount, 1)
    }

    func testUnitStartFailureEndsInFailedAndKeepsDrainUninterrupted() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])
        backend.setStartError(OutputBackendError.startFailed(-10863))

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let pullCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
        }

        output.replacePull { _, _, _ in
            pullCalls.withLock { $0 += 1 }
        }
        output.setRunning(true, token: 1)

        XCTAssertTrue(waitUntil {
            if case .failed(let msg) = output.state {
                return msg.contains("AudioOutputUnitStart")
            }
            return false
        })

        // Failed unit must have been disposed, device listeners removed, and drain kept running smoothly.
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        let pullsAfterFailure = pullCalls.withLock { $0 }
        XCTAssertTrue(waitUntil { pullCalls.withLock { $0 >= pullsAfterFailure + 3 } })

        // Because drain stayed active during startup and `.willStart(onDevice: true)` is only emitted
        // after `unit.start()` succeeds, no bogus device `.willStart` / `.willStop` churn occurred.
        let eventsBeforeDetach = streamEvents.withLock { $0 }
        XCTAssertEqual(eventsBeforeDetach.count, 1)
        if case .willStart(_, let onDevice) = eventsBeforeDetach[0] {
            XCTAssertFalse(onDevice)
        } else {
            XCTFail("Expected continuous drain .willStart, got \(eventsBeforeDetach)")
        }

        output.detachPullAndWait()
        XCTAssertEqual(streamEvents.withLock { $0.last }, .willStop)
        output.stopAndWait(token: 2)
    }

    func testOnStateAndOnDeviceReturnedCanReenterOutputWithoutDeadlock() {
        let backend = FakeOutputBackend()
        backend.setDevices([])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let reenteredRunning = DispatchSemaphore(value: 0)
        let tokenBox = OSAllocatedUnfairLock<UInt64>(initialState: 1)

        output.onDeviceReturned = {
            let next = tokenBox.withLock { t -> UInt64 in
                t += 1
                return t
            }
            output.setRunning(true, token: next)
        }

        output.onState = { _, state in
            if state == .running {
                output.replacePull { _, _, _ in }
                reenteredRunning.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .deviceMissing })

        // Device returns -> onDeviceReturned calls setRunning(true, token: 2) -> onState(.running) calls replacePull!
        backend.setDevices([makeBlackHoleDescriptor(id: 200)])
        backend.emitSystemEvent(.deviceListChanged)

        XCTAssertEqual(reenteredRunning.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .running)

        output.replacePull(nil)
        output.stopAndWait(token: 10)
    }

    // MARK: - Deinit during a control-queue callback must not trap

    func testDeinitDuringControlQueueCallbackDoesNotCrashAndCleansUp() {
        final class OwnerBox: @unchecked Sendable {
            var output: BlackHoleOutput?
            weak var weakOutput: BlackHoleOutput?
        }

        // Case A: Owner drops last reference during `onStreamEvent(.willStart(..., onDevice: true))` on controlQueue.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100)])
            let owner = OSAllocatedUnfairLock<OwnerBox>(initialState: OwnerBox())
            let droppedInCallback = DispatchSemaphore(value: 0)

            do {
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
                owner.withLock { box in
                    box.output = output
                    box.weakOutput = output
                }
                output.onStreamEvent = { event in
                    if case .willStart(_, let onDevice) = event, onDevice {
                        // Drop the owner's last strong reference while executing synchronously on controlQueue!
                        // When the enclosing controlQueue closure exits, `deinit` executes ON controlQueue.
                        owner.withLock { $0.output = nil }
                        droppedInCallback.signal()
                    }
                }
                output.setRunning(true, token: 1)
            }

            XCTAssertEqual(droppedInCallback.wait(timeout: .now() + 10), .success)
            XCTAssertTrue(waitUntil { owner.withLock { $0.weakOutput == nil } })
            XCTAssertTrue(waitUntil {
                backend.openedUnits.count == 1
                    && backend.openedUnits[0].stopAndDisposeCallCount >= 1
                    && !backend.openedUnits[0].isStarted
                    && !backend.hasActiveSystemListeners
                    && backend.activeDeviceListenerIDs.isEmpty
            })
        }

        // Case B: Owner drops last reference during `onStreamEvent(.willStop)` triggered by device loss on controlQueue.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 101)])
            let owner = OSAllocatedUnfairLock<OwnerBox>(initialState: OwnerBox())
            let droppedInWillStop = DispatchSemaphore(value: 0)

            do {
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
                owner.withLock { box in
                    box.output = output
                    box.weakOutput = output
                }
                output.onStreamEvent = { event in
                    if case .willStop = event {
                        owner.withLock { $0.output = nil }
                        droppedInWillStop.signal()
                    }
                }
                output.setRunning(true, token: 1)
                XCTAssertTrue(waitUntil { output.state == .running })
                backend.setDevices([makeBlackHoleDescriptor(id: 101, isAlive: false)])
                backend.emitDeviceEvent(.deviceIsAliveChanged(101), deviceID: 101)
            }

            XCTAssertEqual(droppedInWillStop.wait(timeout: .now() + 10), .success)
            XCTAssertTrue(waitUntil { owner.withLock { $0.weakOutput == nil } })
            XCTAssertTrue(waitUntil {
                backend.openedUnits.count == 1
                    && !backend.openedUnits[0].isStarted
                    && !backend.hasActiveSystemListeners
                    && backend.activeDeviceListenerIDs.isEmpty
            })
        }
    }

    // MARK: - Concurrent stop(t) and start(t+1) commands must never leave dead output reported running

    func testConcurrentStopAndStartTokensAlwaysHonorLastAcceptedCommand() {
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }

        var token: UInt64 = 1
        output.setRunning(true, token: token)
        XCTAssertTrue(waitUntil { output.state == .running })

        let raceQueueA = DispatchQueue(label: "test.race.a", attributes: .concurrent)
        let raceQueueB = DispatchQueue(label: "test.race.b", attributes: .concurrent)

        // Run 150 tight concurrent stop(t+1) vs start(t+2) races, alternating setRunning(false) and stopAndWait.
        for iteration in 0..<150 {
            let stopToken = token + 1
            let startToken = token + 2
            token = startToken

            let useStopAndWait = (iteration % 3 == 0)
            let goA = DispatchSemaphore(value: 0)
            let goB = DispatchSemaphore(value: 0)
            let group = DispatchGroup()

            group.enter()
            raceQueueA.async {
                goA.wait()
                if useStopAndWait {
                    output.stopAndWait(token: stopToken)
                } else {
                    output.setRunning(false, token: stopToken)
                }
                group.leave()
            }

            group.enter()
            raceQueueB.async {
                goB.wait()
                output.setRunning(true, token: startToken)
                group.leave()
            }

            if iteration % 2 == 0 {
                goA.signal()
                goB.signal()
            } else {
                goB.signal()
                goA.signal()
            }
            XCTAssertEqual(group.wait(timeout: .now() + 10), .success)

            // Token `startToken` (highest token) MUST win and leave a genuinely running unit with render enabled.
            XCTAssertTrue(
                waitUntil(timeout: 10.0) {
                    output.state == .running
                        && observations.withLock { $0.last == StateObservation(token: startToken, state: .running) }
                },
                "Iteration \(iteration): startToken \(startToken) did not reach running (state=\(output.state), last=\(String(describing: observations.withLock { $0.last })))"
            )

            let runningUnits = backend.openedUnits.filter { $0.isStarted }
            XCTAssertEqual(
                runningUnits.count,
                1,
                "Iteration \(iteration): expected exactly 1 running unit when state is .running, found \(runningUnits.count)"
            )
            XCTAssertTrue(
                mic_output_rt_is_render_enabled(output.testingRTState),
                "Iteration \(iteration): render must be enabled when reported .running"
            )
        }

        // Verify token monotonicity across all delivered observations.
        let obs = observations.withLock { $0 }
        for i in 1..<obs.count {
            XCTAssertGreaterThanOrEqual(obs[i].token, obs[i - 1].token, "onState tokens must never go backwards")
        }

        output.stopAndWait(token: token + 1)
        XCTAssertTrue(backend.openedUnits.allSatisfy { !$0.isStarted })
    }

    // MARK: - Blocked unit.start() keeps draining with render gated off

    func testBlockedUnitStartKeepsDrainingAndEnablesRenderOnlyAfterStartAndWillStart() {
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let startEntered = DispatchSemaphore(value: 0)
        let allowStartReturn = DispatchSemaphore(value: 0)
        let trace = OSAllocatedUnfairLock<[String]>(initialState: [])

        backend.setStartHook { _ in
            trace.withLock { $0.append("startEntered") }
            startEntered.signal()
            allowStartReturn.wait()
            trace.withLock { $0.append("startReturning") }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let pullCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let maxGapMsLock = OSAllocatedUnfairLock<Double>(initialState: 0)
        let lastPullNsLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let rtRef = SendableRTStateRef(raw: output.testingRTState)

        output.onStreamEvent = { event in
            switch event {
            case .willStop:
                trace.withLock { $0.append("willStop") }
            case .willStart(_, let onDevice):
                if onDevice {
                    XCTAssertFalse(
                        mic_output_rt_is_render_enabled(rtRef.raw),
                        "Render must still be gated off during .willStart(onDevice: true)"
                    )
                }
                trace.withLock { $0.append("willStart:dev=\(onDevice)") }
            }
        }

        output.replacePull { samples, frames, format in
            let now = mic_output_rt_now_ns(rtRef.raw)
            let prev = lastPullNsLock.withLock { p -> UInt64 in
                let old = p
                p = now
                return old
            }
            if prev != 0 && now > prev {
                let gapMs = Double(now - prev) / 1_000_000.0
                maxGapMsLock.withLock { if gapMs > $0 { $0 = gapMs } }
            }
            pullCount.withLock { $0 += 1 }
            for i in 0..<(frames * format.channels) { samples[i] = 1234 }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(startEntered.wait(timeout: .now() + 10), .success)

        // While unit.start() is blocked: state is .starting, render is gated OFF, drain keeps advancing pull!
        XCTAssertEqual(output.state, .starting)
        XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState))

        // Even if an early render callback executes while unit.start() is blocked, it must NOT invoke pull.
        let renderCountBefore = output.metricsSnapshot().callbackCount
        var probeBuf = [Int16](repeating: 99, count: 480 * 2)
        var probeFlags: AudioUnitRenderActionFlags = []
        _ = probeBuf.withUnsafeMutableBufferPointer { buf in
            mic_output_rt_process_buffer(rtRef.raw, buf.baseAddress!, 480, &probeFlags)
        }
        XCTAssertTrue(probeBuf.allSatisfy { $0 == 0 })
        XCTAssertTrue(probeFlags.contains(.unitRenderAction_OutputIsSilence))
        XCTAssertEqual(output.metricsSnapshot().callbackCount, renderCountBefore)

        let drainsAtBlockStart = output.metricsSnapshot().drainCallbackCount
        let blockStartNs = DispatchTime.now().uptimeNanoseconds
        // Hold unit.start() blocked for at least 160 ms (> 100 ms gap budget) AND wait until drain
        // advances pull at least 8 ticks (no fixed sleep before the count comparison).
        XCTAssertTrue(
            waitUntil(timeout: 10.0) {
                let elapsedNs = DispatchTime.now().uptimeNanoseconds - blockStartNs
                let ticks = output.metricsSnapshot().drainCallbackCount - drainsAtBlockStart
                return elapsedNs >= 160_000_000 && ticks >= 8
            },
            "Drain must continue advancing pull while unit.start() is blocked (got \(output.metricsSnapshot().drainCallbackCount - drainsAtBlockStart) ticks)"
        )
        let drainsWhileBlocked = output.metricsSnapshot().drainCallbackCount - drainsAtBlockStart
        XCTAssertGreaterThanOrEqual(
            drainsWhileBlocked,
            8,
            "Drain must continue advancing pull while unit.start() is blocked (got \(drainsWhileBlocked) ticks)"
        )
        XCTAssertEqual(output.state, .starting)

        // Now unblock unit.start(): drain quiesces (.willStop), then .willStart(dev=true), then render enables.
        allowStartReturn.signal()
        XCTAssertTrue(waitUntil { output.state == .running })
        XCTAssertTrue(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertTrue(waitUntil { output.metricsSnapshot().callbackCount >= 3 })

        let measuredMaxGapMs = maxGapMsLock.withLock { $0 }
        let maxGapBudgetMs = isCIEnvironment ? 500.0 : 100.0
        print(String(format: "OUTPUT_START_HANDOFF_GAP_PROOF maxGapMs=%.2f budgetMs=%.1f ci=%@", measuredMaxGapMs, maxGapBudgetMs, isCIEnvironment ? "true" : "false"))
        XCTAssertLessThanOrEqual(
            measuredMaxGapMs,
            maxGapBudgetMs,
            "Pull must never stall past budget across blocked unit.start() and handoff (measured \(measuredMaxGapMs) ms, budget \(maxGapBudgetMs) ms)"
        )

        // Verify exact handoff sequence: drain active during startEntered..startReturning,
        // THEN drain willStop, THEN device willStart!
        XCTAssertEqual(
            trace.withLock { $0 },
            [
                "willStart:dev=false",
                "startEntered",
                "startReturning",
                "willStop",
                "willStart:dev=true",
            ]
        )

        output.replacePull(nil)
        output.stopAndWait(token: 2)
    }

    // MARK: - Cancelled open never starts device & balances any .willStart

    func testStopAcceptedBetweenOpenAndUnitStartDisposesWithoutCallingStart() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let bindingHookEntered = DispatchSemaphore(value: 0)
        let allowBindingHookReturn = DispatchSemaphore(value: 0)
        backend.setBindingQueryHook { _ in
            bindingHookEntered.signal()
            allowBindingHookReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(bindingHookEntered.wait(timeout: .now() + 10), .success)

        // Stop AFTER openUnit succeeded, RIGHT BEFORE unit.start() would commit to hardware start.
        output.setRunning(false, token: 2)
        allowBindingHookReturn.signal()

        XCTAssertTrue(waitUntil {
            backend.openedUnits.count == 1 && backend.openedUnits[0].stopAndDisposeCallCount >= 1
        })
        usleep(50_000)

        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0, "Cancelled open must never call unit.start()")
        XCTAssertEqual(output.state, .stopped)
        XCTAssertTrue(streamEvents.withLock { $0.isEmpty })
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
    }

    func testStopAcceptedDuringPreOpenDeviceListenerInstallRemovesListenerOnceWithoutOpeningUnit() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let listenerHookEntered = DispatchSemaphore(value: 0)
        let allowListenerHookReturn = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)
        backend.setDeviceListenerHook { _, _ in
            listenerHookEntered.signal()
            allowListenerHookReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(listenerHookEntered.wait(timeout: .now() + 10), .success)

        output.setRunning(false, token: 2)
        allowListenerHookReturn.signal()

        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertEqual(backend.openUnitCallCount, 0, "Cancelled attempt during pre-open listener install must never call openUnit")
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
    }

    func testStopDuringWillStartBalancesWillStopAndNeverEnablesRender() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let willStartEntered = DispatchSemaphore(value: 0)
        let allowWillStartReturn = DispatchSemaphore(value: 0)
        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let renderObservedEnabled = OSAllocatedUnfairLock<Bool>(initialState: false)

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let rtRef = SendableRTStateRef(raw: output.testingRTState)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
            if case .willStart(_, let onDevice) = event, onDevice {
                if mic_output_rt_is_render_enabled(rtRef.raw) {
                    renderObservedEnabled.withLock { $0 = true }
                }
                willStartEntered.signal()
                allowWillStartReturn.wait()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(willStartEntered.wait(timeout: .now() + 10), .success)

        // Accept stop from another thread DURING `.willStart(onDevice: true)`!
        output.setRunning(false, token: 2)
        allowWillStartReturn.signal()

        XCTAssertTrue(waitUntil {
            backend.openedUnits.count == 1
                && backend.openedUnits[0].stopAndDisposeCallCount >= 1
                && streamEvents.withLock { $0.count == 2 }
        })
        usleep(50_000)

        XCTAssertFalse(renderObservedEnabled.withLock { $0 })
        XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertEqual(output.state, .stopped)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(streamEvents.withLock { $0.last }, .willStop, "Outstanding .willStart must be balanced with .willStop")
        XCTAssertFalse(
            observations.withLock { $0.contains(StateObservation(token: 1, state: .running)) },
            "Cancelled attempt must never report .running"
        )
        XCTAssertEqual(observations.withLock { $0.last }, StateObservation(token: 2, state: .stopped))
    }

    // MARK: - Device loss during startup must never report dead unit as .running

    func testDeviceIsAliveLossDuringUnitStartDisposesResumesDrainAndReportsMissing() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let startEntered = DispatchSemaphore(value: 0)
        let allowStartReturn = DispatchSemaphore(value: 0)
        backend.setStartHook { _ in
            startEntered.signal()
            allowStartReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let pullCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.replacePull { _, _, _ in
            pullCount.withLock { $0 += 1 }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(startEntered.wait(timeout: .now() + 10), .success)

        // Device dies while unit.start() is in flight and DeviceIsAlive fires!
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false)])
        backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)
        usleep(20_000)

        allowStartReturn.signal()

        XCTAssertTrue(waitUntil {
            !output.testingIsOpenWorkerBusy
                && observations.withLock { $0 == [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .deviceMissing),
                ] }
        })
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)

        // Drain must still be advancing the attached pull.
        let pullsNow = pullCount.withLock { $0 }
        XCTAssertTrue(waitUntil { pullCount.withLock { $0 >= pullsNow + 3 } })

        output.replacePull(nil)
        output.stopAndWait(token: 2)
    }

    func testDeviceListLossDuringOrdinaryCommandOpenDisposesWithoutStartingAndReportsMissing() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let openEntered = DispatchSemaphore(value: 0)
        let allowOpenReturn = DispatchSemaphore(value: 0)
        backend.setOpenHook { _ in
            openEntered.signal()
            allowOpenReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(openEntered.wait(timeout: .now() + 10), .success)

        // Device disappears via deviceListChanged during an ordinary command open (not a rebuild).
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        usleep(20_000)

        allowOpenReturn.signal()

        XCTAssertTrue(waitUntil {
            !output.testingIsOpenWorkerBusy
                && observations.withLock { $0 == [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .deviceMissing),
                ] }
        })
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertEqual(output.state, .deviceMissing)

        output.stopAndWait(token: 2)
    }

    func testPostStartRevalidationRejectsSilentLossIDMismatchAndCapabilityDrop() {
        // Subcase 1: Device dies silently inside start() with NO HAL event emitted.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])
            backend.setStartHook { _ in
                backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false)])
            }

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
            let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
            output.onState = { token, state in
                observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            }

            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil {
                observations.withLock { $0 == [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .deviceMissing),
                ] }
            })
            XCTAssertFalse(backend.openedUnits[0].isStarted)
            output.stopAndWait(token: 2)
        }

        // Subcase 2: Device ID replaced by a new live device (200) inside start() -> reports .deviceMissing THEN onDeviceReturned!
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])
            backend.setStartHook { _ in
                backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true)])
            }

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
            let events = OSAllocatedUnfairLock<[String]>(initialState: [])
            output.onState = { token, state in
                events.withLock { $0.append("state:\(token):\(state)") }
            }
            output.onDeviceReturned = {
                events.withLock { $0.append("deviceReturned") }
            }

            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil {
                events.withLock { $0 == ["state:1:starting", "state:1:deviceMissing", "deviceReturned"] }
            })
            XCTAssertFalse(backend.openedUnits[0].isStarted)
            output.stopAndWait(token: 2)
        }

        // Subcase 3: Capabilities drop (outputChannels becomes 1) during start() -> rejects and reports .deviceMissing.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, outputChannels: 2)])
            backend.setStartHook { _ in
                backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, outputChannels: 1)])
            }

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
            let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
            output.onState = { token, state in
                observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            }

            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil {
                observations.withLock { $0 == [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .deviceMissing),
                ] }
            })
            XCTAssertFalse(backend.openedUnits[0].isStarted)
            output.stopAndWait(token: 2)
        }
    }

    func testDeviceReturnDuringFailingOpenStillNotifiesDeviceReturnedAfterMissing() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let openEntered = DispatchSemaphore(value: 0)
        let allowOpenReturn = DispatchSemaphore(value: 0)
        backend.setOpenHook { _ in
            openEntered.signal()
            allowOpenReturn.wait()
            // Simulate openUnit failing right as device 100 vanishes, then device 200 appears.
            throw OutputBackendError.deviceNotAlive(uid: BlackHoleOutput.requiredDeviceUID)
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let trace = OSAllocatedUnfairLock<[String]>(initialState: [])
        output.onState = { token, state in
            trace.withLock { $0.append("state:\(token):\(state)") }
        }
        output.onDeviceReturned = {
            trace.withLock { $0.append("deviceReturned") }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(openEntered.wait(timeout: .now() + 10), .success)

        // Device disappears then returns on ID 200 while open #1 is still in flight.
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        usleep(10_000)
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true)])
        backend.emitSystemEvent(.deviceListChanged)
        usleep(10_000)

        allowOpenReturn.signal()

        XCTAssertTrue(waitUntil {
            trace.withLock { $0 == ["state:1:starting", "state:1:deviceMissing", "deviceReturned"] }
        })
        output.stopAndWait(token: 2)
    }

    // MARK: - Blocked rebuild must publish .starting under current token, then terminal result

    func testBlockedRebuildPublishesStartingDuringRebuildAndRunningOnCompletion() {
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let rebuildOpenEntered = DispatchSemaphore(value: 0)
        let allowRebuildOpen = DispatchSemaphore(value: 0)
        backend.setOpenHook { callIndex in
            if callIndex == 2 {
                rebuildOpenEntered.signal()
                allowRebuildOpen.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let pullCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }
        output.replacePull { _, _, _ in
            pullCount.withLock { $0 += 1 }
        }

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil {
            observations.withLock { $0 == [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
            ] }
        })

        // Trigger a live rate change whose rebuild open blocks.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        XCTAssertEqual(rebuildOpenEntered.wait(timeout: .now() + 10), .success)

        // While rebuild is blocked: public state MUST be `.starting` (NOT `.running`!),
        // onState MUST have delivered `(1, .starting)`, and drain MUST keep advancing pull.
        XCTAssertEqual(output.state, .starting)
        XCTAssertTrue(waitUntil {
            observations.withLock { $0 == [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
                StateObservation(token: 1, state: .starting),
            ] }
        })
        let drainsStart = output.metricsSnapshot().drainCallbackCount
        XCTAssertTrue(waitUntil { output.metricsSnapshot().drainCallbackCount >= drainsStart + 4 })
        XCTAssertEqual(output.state, .starting)

        // Unblock rebuild: terminal `.running` is published under the same token (1).
        allowRebuildOpen.signal()
        XCTAssertTrue(waitUntil {
            observations.withLock { $0 == [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
            ] }
        })
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(output.metricsSnapshot().rebuildCount, 1)

        output.replacePull(nil)
        output.stopAndWait(token: 2)
    }

    // MARK: - Listener installation failures roll back, report .failed, and allow retry

    func testListenerInstallationFailuresReportFailedAndAllowReceiverRetry() {
        // Case A: System listener installation failure on initial start.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100)])
            backend.setSystemListenerHook { attempt in
                if attempt == 1 {
                    throw OutputBackendError.listenerInstallationFailed(
                        scope: "system",
                        property: "ServiceRestarted",
                        status: -50
                    )
                }
            }

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
            let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
            let pullCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            output.onState = { token, state in
                observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            }
            output.replacePull { _, _, _ in
                pullCount.withLock { $0 += 1 }
            }

            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil {
                if case .failed(let msg) = output.state {
                    return msg.contains("ServiceRestarted")
                }
                return false
            })
            XCTAssertEqual(backend.openUnitCallCount, 0, "Must not open device when required system monitoring failed")
            XCTAssertFalse(backend.hasActiveSystemListeners)
            XCTAssertTrue(waitUntil { pullCount.withLock { $0 >= 3 } })

            // Receiver retries with next token -> system listener install succeeds on attempt 2.
            output.setRunning(true, token: 2)
            XCTAssertTrue(waitUntil {
                output.state == .running
                    && observations.withLock { $0.last == StateObservation(token: 2, state: .running) }
            })
            XCTAssertTrue(backend.hasActiveSystemListeners)

            output.replacePull(nil)
            output.stopAndWait(token: 3)
        }

        // Case B: Device listener installation failure BEFORE openUnit -> never opens unit, reports .failed.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100)])
            backend.setDeviceListenerHook { _, attempt in
                if attempt == 1 {
                    throw OutputBackendError.listenerInstallationFailed(
                        scope: "device(100)",
                        property: "DeviceIsAlive",
                        status: -50
                    )
                }
            }

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
            output.setRunning(true, token: 1)

            XCTAssertTrue(waitUntil {
                if case .failed(let msg) = output.state {
                    return msg.contains("DeviceIsAlive")
                }
                return false
            })
            XCTAssertEqual(backend.openedUnits.count, 0, "Must never open a unit when pre-open device listener install fails")
            XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
            XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)

            // Retry with token 2 succeeds.
            output.setRunning(true, token: 2)
            XCTAssertTrue(waitUntil { output.state == .running })
            XCTAssertEqual(backend.openedUnits.count, 1)
            XCTAssertEqual(backend.openedUnits[0].startCallCount, 1)
            XCTAssertEqual(backend.activeDeviceListenerIDs, [100])

            output.stopAndWait(token: 3)
            XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
            XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
        }

        // Case C: System listener reinstallation failure after coreaudiod restart -> reports .failed so receiver retries.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100)])
            backend.setSystemListenerHook { attempt in
                if attempt == 2 {
                    throw OutputBackendError.listenerInstallationFailed(
                        scope: "system",
                        property: "Devices",
                        status: -50
                    )
                }
            }

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil { output.state == .running })

            backend.emitSystemEvent(.audioServiceRestarted)
            XCTAssertTrue(waitUntil {
                if case .failed(let msg) = output.state {
                    return msg.contains("Devices")
                }
                return false
            })
            XCTAssertFalse(backend.openedUnits[0].isStarted)
            XCTAssertFalse(backend.hasActiveSystemListeners)

            // Receiver retry with token 2 succeeds (attempt 3).
            output.setRunning(true, token: 2)
            XCTAssertTrue(waitUntil { output.state == .running })
            XCTAssertTrue(backend.hasActiveSystemListeners)

            output.stopAndWait(token: 3)
        }
    }

    func testCoreAudioBackendDeviceListenerFailureThrowsAndRollsBack() {
        let backend = CoreAudioOutputBackend()
        let invalidID = AudioObjectID(kAudioObjectUnknown)

        XCTAssertThrowsError(
            try backend.installDeviceListeners(deviceID: invalidID, serviceGeneration: 0) { _ in }
        ) { error in
            guard case OutputBackendError.listenerInstallationFailed = error else {
                return XCTFail("Expected listenerInstallationFailed, got \(error)")
            }
        }
        XCTAssertEqual(backend.installedDeviceListenerCount(deviceID: invalidID), 0)
        XCTAssertEqual(backend.installedDeviceListenerRegistrationCount, 0)

        // Removing an unknown handle is a safe no-op.
        backend.removeDeviceListeners(DeviceListenerRegistration(id: 999, deviceID: invalidID, serviceGeneration: 0))
        XCTAssertEqual(backend.installedDeviceListenerRegistrationCount, 0)
    }

    func testCoreAudioBackendRejectsInvalidDescriptorsBeforeCreatingAudioUnit() {
        let backend = CoreAudioOutputBackend()
        let rt = mic_output_rt_state_create(48_000, 2, 1024, nil)!
        defer { mic_output_rt_state_destroy(rt) }
        let rtRef = SendableRTStateRef(raw: rt)

        XCTAssertNil(backend.findDevice(exactUID: "NonExistent_Device_UID_For_Unit_Test"))
        XCTAssertFalse(backend.isDeviceAlive(deviceID: AudioObjectID(kAudioObjectUnknown)))

        let wrongUID = makeBlackHoleDescriptor(uid: "BlackHole16ch_UID")
        XCTAssertThrowsError(
            try backend.openUnit(
                for: wrongUID,
                requiredUID: BlackHoleOutput.requiredDeviceUID,
                clientFormat: BlackHoleOutput.clientFormat,
                rtState: rtRef
            )
        ) { error in
            XCTAssertEqual(error as? OutputBackendError, .deviceNotFound(uid: BlackHoleOutput.requiredDeviceUID))
        }

        let deadDevice = makeBlackHoleDescriptor(isAlive: false)
        XCTAssertThrowsError(
            try backend.openUnit(
                for: deadDevice,
                requiredUID: BlackHoleOutput.requiredDeviceUID,
                clientFormat: BlackHoleOutput.clientFormat,
                rtState: rtRef
            )
        ) { error in
            XCTAssertEqual(error as? OutputBackendError, .deviceNotAlive(uid: BlackHoleOutput.requiredDeviceUID))
        }

        let monoDevice = makeBlackHoleDescriptor(outputChannels: 1)
        XCTAssertThrowsError(
            try backend.openUnit(
                for: monoDevice,
                requiredUID: BlackHoleOutput.requiredDeviceUID,
                clientFormat: BlackHoleOutput.clientFormat,
                rtState: rtRef
            )
        ) { error in
            XCTAssertEqual(error as? OutputBackendError, .insufficientOutputChannels(found: 1, required: 2))
        }

        let badFormat = makeBlackHoleDescriptor(streamFormatValid: false)
        XCTAssertThrowsError(
            try backend.openUnit(
                for: badFormat,
                requiredUID: BlackHoleOutput.requiredDeviceUID,
                clientFormat: BlackHoleOutput.clientFormat,
                rtState: rtRef
            )
        )
    }

    // MARK: - Stop or event during binding / UID query never starts hardware

    func testStopDuringBindingQueryInsideStartRefusesHardwareStart() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let bindingQueryEntered = DispatchSemaphore(value: 0)
        let allowBindingQueryReturn = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)
        let stopObserved = DispatchSemaphore(value: 0)

        backend.setBindingQueryHook { _ in
            bindingQueryEntered.signal()
            allowBindingQueryReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 2 && state == .stopped {
                stopObserved.signal()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(bindingQueryEntered.wait(timeout: .now() + 10), .success)

        // Stop accepted DURING synchronous binding query inside unit.start().
        output.setRunning(false, token: 2)
        allowBindingQueryReturn.signal()

        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(stopObserved.wait(timeout: .now() + 10), .success)

        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertEqual(backend.openedUnits[0].startAttemptCount, 1)
        XCTAssertEqual(backend.openedUnits[0].startCancelledCount, 1)
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0, "Hardware start must never run after stop during binding query")
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertFalse(observations.withLock { $0.contains(StateObservation(token: 1, state: .running)) })
    }

    func testStopDuringUIDQueryInsideStartRefusesHardwareStart() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let uidQueryEntered = DispatchSemaphore(value: 0)
        let allowUIDQueryReturn = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)
        let stopObserved = DispatchSemaphore(value: 0)

        backend.setUIDQueryHook { _ in
            uidQueryEntered.signal()
            allowUIDQueryReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            if token == 2 && state == .stopped {
                stopObserved.signal()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(uidQueryEntered.wait(timeout: .now() + 10), .success)

        // Stop accepted DURING synchronous UID query inside unit.start().
        output.setRunning(false, token: 2)
        allowUIDQueryReturn.signal()

        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(stopObserved.wait(timeout: .now() + 10), .success)

        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertEqual(backend.openedUnits[0].startAttemptCount, 1)
        XCTAssertEqual(backend.openedUnits[0].startCancelledCount, 1)
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0, "Hardware start must never run after stop during UID query")
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
    }

    func testExternalEventDuringBindingQueryRefusesStaleHardwareStartAndStartsOver() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let bindingQueryEntered = DispatchSemaphore(value: 0)
        let allowBindingQueryReturn = DispatchSemaphore(value: 0)
        let runningAt96k = DispatchSemaphore(value: 0)
        let firstBlocked = OSAllocatedUnfairLock<Bool>(initialState: false)

        backend.setBindingQueryHook { _ in
            let shouldBlock = firstBlocked.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if shouldBlock {
                bindingQueryEntered.signal()
                allowBindingQueryReturn.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if state == .running {
                runningAt96k.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(bindingQueryEntered.wait(timeout: .now() + 10), .success)

        // Rate change arrives while unit #1 is blocked in its binding query -> advances eventGeneration.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        allowBindingQueryReturn.signal()

        XCTAssertEqual(runningAt96k.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.openedUnits.count, 2)
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0, "Stale 48 kHz unit must not start hardware after eventGeneration changed")
        XCTAssertEqual(backend.openedUnits[0].startCancelledCount, 1)
        XCTAssertEqual(backend.openedUnits[1].startCallCount, 1)
        XCTAssertEqual(backend.openedUnits[1].deviceSampleRate, 96_000)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(
            observations.withLock { $0 },
            [StateObservation(token: 1, state: .starting), StateObservation(token: 1, state: .running)]
        )

        output.stopAndWait(token: 2)
    }

    func testCoreAudioOutputUnitRefusesHardwareStartWhenValidityFlipsDuringBindingOrUIDQuery() {
        let dummyUnit = AudioUnit(bitPattern: 0x1000)!

        for blockInUIDQuery in [false, true] {
            let queryEntered = DispatchSemaphore(value: 0)
            let allowQueryReturn = DispatchSemaphore(value: 0)
            let validLock = OSAllocatedUnfairLock<Bool>(initialState: true)
            let startCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

            let ops = CoreAudioUnitOperations(
                readBoundDeviceID: { _ in
                    if !blockInUIDQuery {
                        queryEntered.signal()
                        allowQueryReturn.wait()
                    }
                    return 100
                },
                readDeviceUID: { _ in
                    if blockInUIDQuery {
                        queryEntered.signal()
                        allowQueryReturn.wait()
                    }
                    return BlackHoleOutput.requiredDeviceUID
                },
                startUnit: { _ in
                    startCalls.withLock { $0 += 1 }
                    return noErr
                },
                stopUnit: { _ in noErr },
                uninitializeUnit: { _ in noErr },
                disposeUnit: { _ in noErr }
            )

            let unit = CoreAudioOutputUnit(
                unit: dummyUnit,
                deviceID: 100,
                deviceUID: BlackHoleOutput.requiredDeviceUID,
                requiredUID: BlackHoleOutput.requiredDeviceUID,
                deviceSampleRate: 48_000,
                deviceBufferFrames: 512,
                timing: BlackHoleOutput.drainTiming,
                operations: ops
            )

            let startDone = DispatchSemaphore(value: 0)
            let thrownError = OSAllocatedUnfairLock<Error?>(initialState: nil)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try unit.start {
                        validLock.withLock { $0 }
                    }
                } catch {
                    thrownError.withLock { $0 = error }
                }
                startDone.signal()
            }

            XCTAssertEqual(queryEntered.wait(timeout: .now() + 10), .success)
            validLock.withLock { $0 = false }
            allowQueryReturn.signal()
            XCTAssertEqual(startDone.wait(timeout: .now() + 10), .success)

            XCTAssertEqual(
                thrownError.withLock { $0 as? OutputBackendError },
                .startCancelled,
                "CoreAudioOutputUnit.start must throw .startCancelled when invalidated during \(blockInUIDQuery ? "UID" : "binding") query"
            )
            XCTAssertEqual(
                startCalls.withLock { $0 },
                0,
                "AudioOutputUnitStart must not be called after invalidation during \(blockInUIDQuery ? "UID" : "binding") query"
            )
            unit.stopAndDispose()
        }
    }

    // MARK: - Loss or restart during synchronous .willStart never produces .running

    func testDeviceRemovalDuringWillStartNeverPublishesRunningOrEnablesRender() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let willStartEntered = DispatchSemaphore(value: 0)
        let allowWillStartReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)

        let streamEvents = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let renderObservedEnabled = OSAllocatedUnfairLock<Bool>(initialState: false)

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let rtRef = SendableRTStateRef(raw: output.testingRTState)

        output.onState = { token, state in
            if mic_output_rt_is_render_enabled(rtRef.raw) {
                renderObservedEnabled.withLock { $0 = true }
            }
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.onStreamEvent = { event in
            streamEvents.withLock { $0.append(event) }
            if case .willStart(_, let onDevice) = event, onDevice {
                willStartEntered.signal()
                allowWillStartReturn.wait()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(willStartEntered.wait(timeout: .now() + 10), .success)

        // Device removal arrives DURING synchronous .willStart(onDevice: true).
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        allowWillStartReturn.signal()

        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)

        XCTAssertFalse(renderObservedEnabled.withLock { $0 }, "Render must never be enabled after device removal during .willStart")
        XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ],
            "Device removal during .willStart must never produce a false .running"
        )
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(streamEvents.withLock { $0.count }, 2)
        XCTAssertEqual(streamEvents.withLock { $0.last }, .willStop)

        output.stopAndWait(token: 2)
    }

    func testServiceRestartDuringWillStartNeverPublishesRunningOrEnablesRender() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let willStartEntered = DispatchSemaphore(value: 0)
        let allowWillStartReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let returnedObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)

        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.onDeviceReturned = {
            returnedObserved.signal()
        }
        output.onStreamEvent = { event in
            if case .willStart(_, let onDevice) = event, onDevice {
                willStartEntered.signal()
                allowWillStartReturn.wait()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(willStartEntered.wait(timeout: .now() + 10), .success)

        // Core Audio daemon restarts with fresh device ID 200 during synchronous .willStart.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true)])
        backend.emitSystemEvent(.audioServiceRestarted)
        allowWillStartReturn.signal()

        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(returnedObserved.wait(timeout: .now() + 10), .success)

        XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertEqual(backend.systemListenerInstallCount, 2)

        output.stopAndWait(token: 2)
    }

    func testRateChangeDuringWillStartAbortsCommitAndStartsOverAtNewRate() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let willStartEntered = DispatchSemaphore(value: 0)
        let allowWillStartReturn = DispatchSemaphore(value: 0)
        let runningObserved = DispatchSemaphore(value: 0)
        let firstWillStart = OSAllocatedUnfairLock<Bool>(initialState: false)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if state == .running {
                runningObserved.signal()
            }
        }
        output.onStreamEvent = { event in
            if case .willStart(_, let onDevice) = event, onDevice {
                let shouldBlock = firstWillStart.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldBlock {
                    willStartEntered.signal()
                    allowWillStartReturn.wait()
                }
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(willStartEntered.wait(timeout: .now() + 10), .success)

        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        allowWillStartReturn.signal()

        XCTAssertEqual(runningObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(backend.openedUnits.count, 2)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertTrue(backend.openedUnits[1].isStarted)
        XCTAssertEqual(backend.openedUnits[1].deviceSampleRate, 96_000)
        // Must NEVER have published .running for the aborted 48 kHz unit!
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
            ]
        )

        output.stopAndWait(token: 2)
    }

    // MARK: - Newer running token must never suppress a required rebuild

    func testNewerRunningTokenDuringRateChangeDoesNotSuppressRebuild() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000, bufferFrameSize: 512)])

        let initialRunning = DispatchSemaphore(value: 0)
        let beforeRebuildEntered = DispatchSemaphore(value: 0)
        let allowRebuildProceed = DispatchSemaphore(value: 0)
        let rebuiltRunningUnderToken2 = DispatchSemaphore(value: 0)

        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .running {
                initialRunning.signal()
            } else if token == 2 && state == .running {
                rebuiltRunningUnderToken2.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(initialRunning.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 48_000)

        // Arm deterministic gate right before `beginRebuildOnControlQueue` detaches the running unit.
        output.testingBeforeBeginRebuildHook = {
            beforeRebuildEntered.signal()
            allowRebuildProceed.wait()
        }

        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000, bufferFrameSize: 512)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        XCTAssertEqual(beforeRebuildEntered.wait(timeout: .now() + 10), .success)

        // Concurrent newer running token updates active token while the rate-change handler is in flight!
        output.setRunning(true, token: 2)
        allowRebuildProceed.signal()

        XCTAssertEqual(rebuiltRunningUnderToken2.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(output.metricsSnapshot().rebuildCount, 1)
        XCTAssertEqual(output.timing.ioBufferSeconds, 512.0 / 96_000.0, accuracy: 1e-6)
        XCTAssertEqual(backend.openedUnits.count, 2)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertTrue(backend.openedUnits[1].isStarted)
        XCTAssertEqual(backend.openedUnits[1].deviceSampleRate, 96_000)
        // Token 2 must transition through `.starting` then `.running` at 96 kHz — NEVER a stale `.running` at 48 kHz!
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
                StateObservation(token: 2, state: .starting),
                StateObservation(token: 2, state: .running),
            ]
        )

        output.stopAndWait(token: 3)
    }

    func testNewerRunningTokenDuringDeviceListFindDeviceDoesNotSuppressRebuild() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000, bufferFrameSize: 512)])

        let initialRunning = DispatchSemaphore(value: 0)
        let findEntered = DispatchSemaphore(value: 0)
        let allowFindReturn = DispatchSemaphore(value: 0)
        let rebuiltRunningUnderToken2 = DispatchSemaphore(value: 0)
        let blockNextFind = OSAllocatedUnfairLock<Bool>(initialState: false)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        backend.setFindDeviceHook { _ in
            let shouldBlock = blockNextFind.withLock { armed -> Bool in
                guard armed else { return false }
                armed = false
                return true
            }
            if shouldBlock {
                findEntered.signal()
                allowFindReturn.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .running {
                initialRunning.signal()
            } else if token == 2 && state == .running {
                rebuiltRunningUnderToken2.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(initialRunning.wait(timeout: .now() + 10), .success)

        // Arm findDevice gate on the upcoming deviceListChanged rebuild check.
        blockNextFind.withLock { $0 = true }
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000, bufferFrameSize: 256)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(findEntered.wait(timeout: .now() + 10), .success)

        output.setRunning(true, token: 2)
        allowFindReturn.signal()

        XCTAssertEqual(rebuiltRunningUnderToken2.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(output.metricsSnapshot().deviceBufferFrames, 256)
        XCTAssertEqual(output.metricsSnapshot().rebuildCount, 1)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
                StateObservation(token: 2, state: .starting),
                StateObservation(token: 2, state: .running),
            ]
        )

        output.stopAndWait(token: 3)
    }

    func testDeviceLossArrivingBeforeRebuildCommitAbortsRebuildAndPublishesMissing() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let initialRunning = DispatchSemaphore(value: 0)
        let beforeRebuildEntered = DispatchSemaphore(value: 0)
        let allowRebuildProceed = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .running {
                initialRunning.signal()
            } else if state == .deviceMissing {
                missingObserved.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(initialRunning.wait(timeout: .now() + 10), .success)

        output.testingBeforeBeginRebuildHook = {
            beforeRebuildEntered.signal()
            allowRebuildProceed.wait()
        }

        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        XCTAssertEqual(beforeRebuildEntered.wait(timeout: .now() + 10), .success)

        // Device disappears right before `beginRebuildOnControlQueue` commits `.starting`.
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        allowRebuildProceed.signal()

        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(backend.openUnitCallCount, 1, "Must not launch a rebuild open after device disappeared")
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )

        output.stopAndWait(token: 2)
    }

    // MARK: - Blocked worker never delays reports and never overlaps

    func testDeviceIsAliveLossWhileUnitStartBlockedPublishesMissingBeforeGateRelease() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let startEntered = DispatchSemaphore(value: 0)
        let allowStartReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)

        backend.setStartHook { _ in
            startEntered.signal()
            allowStartReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(startEntered.wait(timeout: .now() + 10), .success)

        // Device dies while unit.start() is still blocked.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false)])
        backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)

        // MUST publish .deviceMissing BEFORE releasing the start gate!
        XCTAssertEqual(
            missingObserved.wait(timeout: .now() + 10),
            .success,
            "Blocked unit.start() must not delay publishing .deviceMissing"
        )
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertTrue(output.testingIsOpenWorkerBusy, "Blocked worker must still hold the single-worker slot until it returns")

        // Now release the start gate: blocked worker must dispose its orphaned unit without duplicate reports.
        allowStartReturn.signal()
        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)

        XCTAssertFalse(output.testingIsOpenWorkerBusy)
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )

        output.stopAndWait(token: 2)
    }

    func testServiceRestartWhileUnitStartBlockedPublishesMissingBeforeGateRelease() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let startEntered = DispatchSemaphore(value: 0)
        let allowStartReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let returnedObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)

        backend.setStartHook { _ in
            startEntered.signal()
            allowStartReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let trace = OSAllocatedUnfairLock<[String]>(initialState: [])
        output.onState = { token, state in
            trace.withLock { $0.append("state:\(token):\(state)") }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.onDeviceReturned = {
            trace.withLock { $0.append("deviceReturned") }
            returnedObserved.signal()
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(startEntered.wait(timeout: .now() + 10), .success)

        // Daemon restarts with replacement device 200 while unit.start() on 100 is blocked.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true)])
        backend.emitSystemEvent(.audioServiceRestarted)

        // Both .deviceMissing and onDeviceReturned MUST arrive BEFORE releasing the start gate!
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(returnedObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(
            trace.withLock { $0 },
            ["state:1:starting", "state:1:deviceMissing", "deviceReturned"]
        )

        allowStartReturn.signal()
        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)

        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertEqual(
            trace.withLock { $0 },
            ["state:1:starting", "state:1:deviceMissing", "deviceReturned"]
        )

        output.stopAndWait(token: 2)
    }

    func testRetryStartWhilePreviousWorkerBlockedPublishesStartingAtOnceAndNeverRunsTwoWorkers() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let start1Entered = DispatchSemaphore(value: 0)
        let allowStart1Return = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let returnedObserved = DispatchSemaphore(value: 0)
        let token2StartingObserved = DispatchSemaphore(value: 0)
        let token2RunningObserved = DispatchSemaphore(value: 0)
        let worker1Finished = DispatchSemaphore(value: 0)

        let workerConcurrency = OSAllocatedUnfairLock<(active: Int, max: Int)>(initialState: (0, 0))
        let firstWorkerEnded = OSAllocatedUnfairLock<Bool>(initialState: false)

        backend.setStartHook { unit in
            if unit.deviceID == 100 {
                start1Entered.signal()
                allowStart1Return.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            } else if token == 2 && state == .starting {
                token2StartingObserved.signal()
            } else if token == 2 && state == .running {
                token2RunningObserved.signal()
            }
        }
        output.onDeviceReturned = {
            returnedObserved.signal()
        }
        output.testingOnWorkerBegin = { _ in
            workerConcurrency.withLock { st in
                st.active += 1
                if st.active > st.max { st.max = st.active }
            }
        }
        output.testingOnWorkerEnd = { attemptID in
            workerConcurrency.withLock { st in
                st.active -= 1
            }
            if attemptID == 1 {
                firstWorkerEnded.withLock { $0 = true }
                worker1Finished.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(start1Entered.wait(timeout: .now() + 10), .success)

        // Device 100 dies -> .deviceMissing arrives immediately while worker 1 is still blocked.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false)])
        backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)

        // Device 200 appears -> onDeviceReturned arrives immediately while worker 1 is still blocked.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(returnedObserved.wait(timeout: .now() + 10), .success)

        // Receiver retries with token 2 while worker 1 is STILL blocked!
        output.setRunning(true, token: 2)

        // (2, .starting) MUST be published at once WITHOUT waiting for worker 1,
        // and NO second worker may start until worker 1 returns!
        XCTAssertEqual(token2StartingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .starting)
        XCTAssertEqual(backend.openUnitCallCount, 1, "Must not start a second worker while worker 1 is still blocked")
        XCTAssertEqual(workerConcurrency.withLock { $0.max }, 1)
        XCTAssertFalse(firstWorkerEnded.withLock { $0 })

        // Release worker 1: it disposes unit 1 (id 100), then worker 2 launches and reaches (2, .running) on id 200.
        allowStart1Return.signal()
        XCTAssertEqual(worker1Finished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(token2RunningObserved.wait(timeout: .now() + 10), .success)

        XCTAssertEqual(workerConcurrency.withLock { $0.max }, 1, "Never run two workers at a time")
        XCTAssertEqual(backend.maxConcurrentOpenUnitCalls, 1)
        XCTAssertEqual(backend.openedUnits.count, 2)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertTrue(backend.openedUnits[1].isStarted)
        XCTAssertEqual(backend.openedUnits[1].deviceID, 200)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 200)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
                StateObservation(token: 2, state: .starting),
                StateObservation(token: 2, state: .running),
            ]
        )

        output.stopAndWait(token: 3)
    }

    func testRateChangeWhileWorkerBlockedDisposesStaleUnitAndRebuildsSerially() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let start1Entered = DispatchSemaphore(value: 0)
        let allowStart1Return = DispatchSemaphore(value: 0)
        let runningAt96k = DispatchSemaphore(value: 0)
        let workerConcurrency = OSAllocatedUnfairLock<(active: Int, max: Int)>(initialState: (0, 0))

        backend.setStartHook { unit in
            if unit.deviceSampleRate == 48_000 {
                start1Entered.signal()
                allowStart1Return.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { _, state in
            if state == .running {
                runningAt96k.signal()
            }
        }
        output.testingOnWorkerBegin = { _ in
            workerConcurrency.withLock { st in
                st.active += 1
                if st.active > st.max { st.max = st.active }
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerConcurrency.withLock { $0.active -= 1 }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(start1Entered.wait(timeout: .now() + 10), .success)

        // Rate changes while worker 1 (48 kHz) is blocked inside unit.start().
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 96_000)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)

        XCTAssertEqual(backend.openUnitCallCount, 1, "Must not overlap a second worker before worker 1 exits")
        allowStart1Return.signal()

        XCTAssertEqual(runningAt96k.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(workerConcurrency.withLock { $0.max }, 1)
        XCTAssertEqual(backend.openedUnits.count, 2)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertTrue(backend.openedUnits[1].isStarted)
        XCTAssertEqual(backend.openedUnits[1].deviceSampleRate, 96_000)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)

        output.stopAndWait(token: 2)
    }

    func testDeviceListLossWhileOpenUnitBlockedPublishesMissingBeforeGateRelease() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let openEntered = DispatchSemaphore(value: 0)
        let allowOpenReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)

        backend.setOpenHook { _ in
            openEntered.signal()
            allowOpenReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(openEntered.wait(timeout: .now() + 10), .success)

        // Device disappears while openUnit() is blocked.
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)

        // MUST publish .deviceMissing BEFORE releasing openGate!
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertTrue(output.testingIsOpenWorkerBusy)

        allowOpenReturn.signal()
        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)

        XCTAssertFalse(output.testingIsOpenWorkerBusy)
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )

        output.stopAndWait(token: 2)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
    }

    // MARK: - Pre-open listeners, post-install alive read, and continuous rebuild monitoring

    func testDeviceIsAliveOnlyLossWhileOpenUnitBlockedPublishesMissingBeforeGateRelease() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let openEntered = DispatchSemaphore(value: 0)
        let allowOpenReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)

        backend.setOpenHook { _ in
            openEntered.signal()
            allowOpenReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(openEntered.wait(timeout: .now() + 10), .success)

        // Device listeners MUST already be installed and alive property read BEFORE openUnit runs.
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100], "Device listeners must be installed before openUnit")
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        XCTAssertGreaterThanOrEqual(backend.isDeviceAliveCallCount, 1, "Alive property must be read once after listener installation")

        // Emit ONLY deviceIsAliveChanged while openUnit is still blocked (no deviceListChanged or serviceRestarted).
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false)])
        backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)

        // MUST publish .deviceMissing BEFORE releasing the openUnit gate!
        XCTAssertEqual(
            missingObserved.wait(timeout: .now() + 10),
            .success,
            "Alive-only loss during blocked openUnit must publish .deviceMissing before worker is released"
        )
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertTrue(output.testingIsOpenWorkerBusy)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)

        allowOpenReturn.signal()
        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)

        XCTAssertFalse(output.testingIsOpenWorkerBusy)
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertEqual(backend.openedUnits[0].startCallCount, 0)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )

        output.stopAndWait(token: 2)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
    }

    func testDeviceIsAliveOnlyLossWhileUnitStartBlockedWithQueuedRateChangePublishesMissingBeforeGateRelease() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let startEntered = DispatchSemaphore(value: 0)
        let allowStartReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)

        backend.setStartHook { _ in
            startEntered.signal()
            allowStartReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(startEntered.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])

        // Queue a rate-change rebuild while unit.start() is blocked.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 96_000)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)

        XCTAssertTrue(
            waitUntil { output.testingHasPendingAttempt },
            "Rate change during blocked unit.start() must queue a pending replacement attempt"
        )
        XCTAssertEqual(output.state, .starting)
        XCTAssertEqual(
            backend.activeDeviceListenerIDs,
            [100],
            "Device listeners must remain installed across a queued rebuild while blocked worker winds down"
        )
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // Emit ONLY deviceIsAliveChanged while unit.start() is STILL blocked and rebuild is queued.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false, sampleRate: 96_000)])
        backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)

        // MUST publish .deviceMissing BEFORE releasing the start gate!
        XCTAssertEqual(
            missingObserved.wait(timeout: .now() + 10),
            .success,
            "Alive-only loss during blocked unit.start() with queued rate change must publish .deviceMissing before worker is released"
        )
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertTrue(output.testingIsOpenWorkerBusy)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)

        allowStartReturn.signal()
        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })

        XCTAssertFalse(output.testingIsOpenWorkerBusy)
        XCTAssertEqual(backend.openUnitCallCount, 1, "Queued rebuild must be cancelled once device loss occurred")
        XCTAssertEqual(backend.openedUnits.count, 1)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertGreaterThanOrEqual(backend.openedUnits[0].stopAndDisposeCallCount, 1)
        XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )

        output.stopAndWait(token: 2)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
    }

    func testDeviceLossJustBeforeAliveListenerInstallationCaughtByPostInstallAliveRead() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        // Device dies right before installDeviceListeners completes, emitting NO deviceIsAliveChanged event.
        backend.setDeviceListenerHook { deviceID, _ in
            backend.setDevices([makeBlackHoleDescriptor(id: deviceID, isAlive: false)])
        }

        let missingObserved = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.testingOnWorkerEnd = { _ in
            workerFinished.signal()
        }

        output.setRunning(true, token: 1)

        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(workerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(backend.openUnitCallCount, 0, "Post-install alive read must catch death before calling openUnit")
        XCTAssertEqual(backend.isDeviceAliveCallCount, 1)
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
            ]
        )

        output.stopAndWait(token: 2)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
    }

    func testLiveRebuildKeepsDeviceListenerInstalledContinuouslyAndNeverDoubleRemoves() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let initialRunning = DispatchSemaphore(value: 0)
        let willStopEntered = DispatchSemaphore(value: 0)
        let allowWillStopReturn = DispatchSemaphore(value: 0)
        let rebuiltRunning = DispatchSemaphore(value: 0)
        let gateNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
        let activeListenersDuringWillStop = OSAllocatedUnfairLock<Set<AudioObjectID>>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let runCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        output.onState = { _, state in
            if state == .running {
                let n = runCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    initialRunning.signal()
                } else if n == 2 {
                    rebuiltRunning.signal()
                }
            }
        }
        output.onStreamEvent = { event in
            if case .willStop = event {
                let shouldGate = gateNextWillStop.withLock { armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }
                if shouldGate {
                    activeListenersDuringWillStop.withLock { $0 = backend.activeDeviceListenerIDs }
                    willStopEntered.signal()
                    allowWillStopReturn.wait()
                }
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(initialRunning.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 0)

        // Trigger live rate change to 96 kHz and pause during rebuild's .willStop.
        gateNextWillStop.withLock { $0 = true }
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 96_000)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)

        XCTAssertEqual(willStopEntered.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(
            activeListenersDuringWillStop.withLock { $0 },
            [100],
            "Device listeners must remain continuously installed across live rebuild .willStop"
        )
        allowWillStopReturn.signal()

        XCTAssertEqual(rebuiltRunning.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])
        XCTAssertEqual(backend.deviceListenerInstallCount, 1, "Same-device rebuild must keep existing listener without dropping it")
        XCTAssertEqual(backend.deviceListenerRemoveCount, 0)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)

        output.stopAndWait(token: 2)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
    }

    // MARK: - A -> B -> B dead (alive-only) while A is blocked in openUnit or start()

    private func runBlockedABDeadThenCPlaysOnceRegression(blockInStart: Bool) {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let gateAEntered = DispatchSemaphore(value: 0)
        let allowAReturn = DispatchSemaphore(value: 0)
        let token1MissingObserved = DispatchSemaphore(value: 0)
        let firstDeviceReturnedObserved = DispatchSemaphore(value: 0)
        let token2StartingObserved = DispatchSemaphore(value: 0)
        let token2MissingObserved = DispatchSemaphore(value: 0)
        let secondDeviceReturnedObserved = DispatchSemaphore(value: 0)
        let token3StartingObserved = DispatchSemaphore(value: 0)
        let token3RunningObserved = DispatchSemaphore(value: 0)
        let workerAFinished = DispatchSemaphore(value: 0)

        let workerConcurrency = OSAllocatedUnfairLock<(active: Int, max: Int)>(initialState: (0, 0))
        let returnCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        if blockInStart {
            backend.setStartHook { unit in
                if unit.deviceID == 100 {
                    gateAEntered.signal()
                    allowAReturn.wait()
                }
            }
        } else {
            backend.setOpenHook { callIndex in
                if callIndex == 1 {
                    gateAEntered.signal()
                    allowAReturn.wait()
                }
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                token1MissingObserved.signal()
            } else if token == 2 && state == .starting {
                token2StartingObserved.signal()
            } else if token == 2 && state == .deviceMissing {
                token2MissingObserved.signal()
            } else if token == 3 && state == .starting {
                token3StartingObserved.signal()
            } else if token == 3 && state == .running {
                token3RunningObserved.signal()
            }
        }
        output.onDeviceReturned = {
            let n = returnCount.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 1 {
                firstDeviceReturnedObserved.signal()
            } else if n == 2 {
                secondDeviceReturnedObserved.signal()
            }
        }
        output.testingOnWorkerBegin = { _ in
            workerConcurrency.withLock { st in
                st.active += 1
                if st.active > st.max { st.max = st.active }
            }
        }
        output.testingOnWorkerEnd = { attemptID in
            workerConcurrency.withLock { $0.active -= 1 }
            if attemptID == 1 {
                workerAFinished.signal()
            }
        }

        // Step 1: Device A (100) enters openUnit() or unit.start() and blocks.
        output.setRunning(true, token: 1)
        XCTAssertEqual(gateAEntered.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)
        let aliveReadsAfterA = backend.isDeviceAliveCallCount
        XCTAssertGreaterThanOrEqual(aliveReadsAfterA, 1)

        // Step 2: Replacement B (200) appears while A is STILL blocked.
        // Output must publish (1, .deviceMissing), move DeviceWatch to B, read B's liveness,
        // and fire onDeviceReturned BEFORE A is released.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(token1MissingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(firstDeviceReturnedObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200], "DeviceWatch must move onto returned device B independently of blocked worker A")
        XCTAssertGreaterThan(backend.isDeviceAliveCallCount, aliveReadsAfterA, "Liveness must be read once after installing B's listeners")
        XCTAssertEqual(backend.deviceListenerInstallCount, 2)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)

        // Step 3: Receiver requests start (token 2) while A is STILL blocked.
        // Watch remains on B with zero reinstall and no overlapping worker.
        output.setRunning(true, token: 2)
        XCTAssertEqual(token2StartingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.state, .starting)
        XCTAssertEqual(backend.openUnitCallCount, 1, "Must not start a second worker while A is blocked")
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200])
        XCTAssertEqual(backend.deviceListenerInstallCount, 2, "Watch must stay on B without reinstalling")

        // Step 4: B dies with ONLY deviceIsAliveChanged(200) (no deviceListChanged) BEFORE A is released!
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: false, sampleRate: 48_000)])
        backend.emitDeviceEvent(.deviceIsAliveChanged(200), deviceID: 200)

        XCTAssertEqual(
            token2MissingObserved.wait(timeout: .now() + 10),
            .success,
            "B dying with only deviceIsAliveChanged while A is blocked in \(blockInStart ? "start()" : "openUnit") must publish (2, .deviceMissing) BEFORE A is released"
        )
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertTrue(output.testingIsOpenWorkerBusy, "Worker A must still be blocked")
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty, "Dead B's listeners must be removed when no replacement is present")
        XCTAssertEqual(backend.deviceListenerRemoveCount, 2)

        // Step 5: Device C (300) appears while A is STILL blocked; receiver requests start (token 3).
        backend.setDevices([makeBlackHoleDescriptor(id: 300, isAlive: true, sampleRate: 96_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(secondDeviceReturnedObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [300])
        XCTAssertEqual(backend.deviceListenerInstallCount, 3)

        output.setRunning(true, token: 3)
        XCTAssertEqual(token3StartingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.openUnitCallCount, 1, "C must not open before blocked worker A returns")

        // Step 6: Release A! Worker A disposes A's orphaned unit; C opens and plays EXACTLY ONCE.
        allowAReturn.signal()
        XCTAssertEqual(workerAFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(token3RunningObserved.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })

        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 300)
        XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, 96_000)
        XCTAssertEqual(workerConcurrency.withLock { $0.max }, 1, "Never run two workers concurrently")
        XCTAssertEqual(backend.maxConcurrentOpenUnitCalls, 1)

        let unitsA = backend.openedUnits.filter { $0.deviceID == 100 }
        let unitsB = backend.openedUnits.filter { $0.deviceID == 200 }
        let unitsC = backend.openedUnits.filter { $0.deviceID == 300 }
        XCTAssertEqual(unitsA.count, 1)
        XCTAssertFalse(unitsA[0].isStarted)
        XCTAssertGreaterThanOrEqual(unitsA[0].stopAndDisposeCallCount, 1)
        if !blockInStart {
            XCTAssertEqual(unitsA[0].startCallCount, 0, "Invalidated openUnit(A) must never call hardware start")
        }
        XCTAssertTrue(unitsB.isEmpty, "Dead B must never be opened")
        XCTAssertEqual(unitsC.count, 1, "C must be opened exactly once")
        XCTAssertEqual(unitsC[0].startCallCount, 1, "C must play exactly once")
        XCTAssertTrue(unitsC[0].isStarted)
        XCTAssertTrue(mic_output_rt_is_render_enabled(output.testingRTState))
        XCTAssertEqual(backend.activeDeviceListenerIDs, [300])
        XCTAssertEqual(backend.deviceListenerInstallCount, 3, "Watch moved A -> B -> C with exactly 1 install each")

        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
                StateObservation(token: 2, state: .starting),
                StateObservation(token: 2, state: .deviceMissing),
                StateObservation(token: 3, state: .starting),
                StateObservation(token: 3, state: .running),
            ]
        )

        // Step 7: Stop at the end — listener count must return to zero with exact 1:1 install/remove.
        output.stopAndWait(token: 4)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertFalse(unitsC[0].isStarted)
        XCTAssertFalse(backend.hasActiveSystemListeners)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 3)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 3)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
    }

    func testABReplacementThenBAliveOnlyLossWhileOpenUnitBlockedPublishesMissingBeforeReleaseThenCPlaysOnce() {
        runBlockedABDeadThenCPlaysOnceRegression(blockInStart: false)
    }

    func testABReplacementThenBAliveOnlyLossWhileUnitStartBlockedPublishesMissingBeforeReleaseThenCPlaysOnce() {
        runBlockedABDeadThenCPlaysOnceRegression(blockInStart: true)
    }

    func testReturnedDeviceDeadJustBeforeListenerInstallCaughtByPostInstallAliveReadBeforeDeviceReturned() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        let openAEntered = DispatchSemaphore(value: 0)
        let allowAReturn = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let returnedObserved = DispatchSemaphore(value: 0)
        let runningObserved = DispatchSemaphore(value: 0)

        backend.setOpenHook { callIndex in
            if callIndex == 1 {
                openAEntered.signal()
                allowAReturn.wait()
            }
        }
        // Kill B (200) right before installDeviceListeners(200) returns, emitting NO deviceIsAliveChanged event.
        backend.setDeviceListenerHook { deviceID, _ in
            if deviceID == 200 {
                backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: false)])
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        output.onState = { token, state in
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            } else if token == 2 && state == .running {
                runningObserved.signal()
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
            returnedObserved.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(openAEntered.wait(timeout: .now() + 10), .success)

        // Replace A (100) with B (200), which dies during listener installation.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true)])
        backend.emitSystemEvent(.deviceListChanged)

        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(waitUntil { backend.activeDeviceListenerIDs.isEmpty })
        usleep(30_000)
        XCTAssertEqual(returnedCount.withLock { $0 }, 0, "Dead B caught by post-install liveness read must not fire onDeviceReturned")
        XCTAssertEqual(backend.deviceListenerInstallCount, 2)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 2)

        // Release A, then C (300) appears and plays exactly once.
        allowAReturn.signal()
        XCTAssertTrue(waitUntil { !output.testingIsOpenWorkerBusy })

        backend.setDevices([makeBlackHoleDescriptor(id: 300, isAlive: true)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(returnedObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(returnedCount.withLock { $0 }, 1)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [300])

        output.setRunning(true, token: 2)
        XCTAssertEqual(runningObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 300)
        XCTAssertEqual(backend.openedUnits.filter { $0.deviceID == 300 }.count, 1)
        XCTAssertEqual(backend.openedUnits.filter { $0.deviceID == 300 }[0].startCallCount, 1)

        output.stopAndWait(token: 3)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 3)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 3)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
    }

    // MARK: - Stale-generation listener install + reused AudioObjectID after service restart

    func testStaleGenerationListenerInstallFinishingAfterServiceRestartSameIDDoesNotRemoveCurrentWatch() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let oldInstallEntered = DispatchSemaphore(value: 0)
        let allowOldInstallFinish = DispatchSemaphore(value: 0)
        let newInstallCompleted = DispatchSemaphore(value: 0)
        let token1MissingObserved = DispatchSemaphore(value: 0)
        let deviceReturnedObserved = DispatchSemaphore(value: 0)
        let token2StartingObserved = DispatchSemaphore(value: 0)
        let token2RunningObserved = DispatchSemaphore(value: 0)
        let token2MissingObserved = DispatchSemaphore(value: 0)
        let oldWorkerFinished = DispatchSemaphore(value: 0)

        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        backend.setDeviceListenerHook { deviceID, attempt in
            XCTAssertEqual(deviceID, 100)
            if attempt == 1 {
                // Block the old-generation listener installation for AudioObjectID 100.
                oldInstallEntered.signal()
                allowOldInstallFinish.wait()
            } else if attempt == 2 {
                // New-generation listener installation for the SAME AudioObjectID 100 succeeds.
                newInstallCompleted.signal()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                token1MissingObserved.signal()
            } else if token == 2 && state == .starting {
                token2StartingObserved.signal()
            } else if token == 2 && state == .running {
                token2RunningObserved.signal()
            } else if token == 2 && state == .deviceMissing {
                token2MissingObserved.signal()
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
            deviceReturnedObserved.signal()
        }
        output.testingOnWorkerEnd = { attemptID in
            if attemptID == 1 {
                oldWorkerFinished.signal()
            }
        }

        // 1. Start on old generation; block inside installDeviceListeners(100).
        output.setRunning(true, token: 1)
        XCTAssertEqual(oldInstallEntered.wait(timeout: .now() + 10), .success)

        // 2. Audio service restarts while old installation is blocked; replacement device
        //    reuses the exact same AudioObjectID (100) and is watched immediately.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.audioServiceRestarted)

        XCTAssertEqual(token1MissingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(newInstallCompleted.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(deviceReturnedObserved.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])

        // 3. Receiver starts token 2 (queued behind the still-blocked old worker while new gen is watched).
        output.setRunning(true, token: 2)
        XCTAssertEqual(token2StartingObserved.wait(timeout: .now() + 10), .success)

        // 4. Old-generation installation finishes late and cleans up ONLY its own registration.
        allowOldInstallFinish.signal()
        XCTAssertEqual(oldWorkerFinished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(token2RunningObserved.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 1, "New generation registration must remain intact")
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])

        // 5. New device dies with ONLY deviceIsAliveChanged(100) (no deviceListChanged).
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false, sampleRate: 48_000)])
        let deliveredHandlers = backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)
        XCTAssertEqual(deliveredHandlers, 1, "Exactly one active registration must handle the event (no doubled notifications)")

        XCTAssertEqual(
            token2MissingObserved.wait(timeout: .now() + 10),
            .success,
            "Alive-only device loss must still report .deviceMissing after stale old-generation install cleans up"
        )
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(returnedCount.withLock { $0 }, 1, "No doubled onDeviceReturned notifications")
        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .deviceMissing),
                StateObservation(token: 2, state: .starting),
                StateObservation(token: 2, state: .running),
                StateObservation(token: 2, state: .deviceMissing),
            ],
            "Exact state sequence with no doubled notifications"
        )

        output.stopAndWait(token: 3)
        XCTAssertEqual(output.state, .stopped)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, 2)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 2)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
    }

    func testStaleGenerationInstallCoexistingWithSameIDNewGenDeliversOnceAndRejectsLateStaleBeforeInstall() throws {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])

        // Verify two installations for the SAME AudioObjectID coexist without touching each other.
        let h1Events = OSAllocatedUnfairLock<[BackendEvent]>(initialState: [])
        let h2Events = OSAllocatedUnfairLock<[BackendEvent]>(initialState: [])
        let h1 = try backend.installDeviceListeners(deviceID: 100, serviceGeneration: 0) { event in
            h1Events.withLock { $0.append(event) }
        }
        let h2 = try backend.installDeviceListeners(deviceID: 100, serviceGeneration: 1) { event in
            h2Events.withLock { $0.append(event) }
        }
        XCTAssertNotEqual(h1, h2)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 2)
        XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100), 2)
        XCTAssertEqual(h1Events.withLock { $0 }, [.deviceIsAliveChanged(100)])
        XCTAssertEqual(h2Events.withLock { $0 }, [.deviceIsAliveChanged(100)])

        // Removing h1 leaves h2 completely intact.
        backend.removeDeviceListeners(h1)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 1)
        XCTAssertEqual(backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100), 1)
        XCTAssertEqual(h1Events.withLock { $0 }, [.deviceIsAliveChanged(100)])
        XCTAssertEqual(h2Events.withLock { $0 }, [.deviceIsAliveChanged(100), .sampleRateChanged(100)])

        // Removing h2 brings registration count to zero.
        backend.removeDeviceListeners(h2)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)

        // Now verify DeviceWatch directly:
        // 1. Overlapping old-gen install paused AFTER backend install (inside shouldAdopt) so BOTH
        //    registrations exist in the backend simultaneously for deviceID 100: emitting an event
        //    MUST deliver ONCE (no doubled notifications), old cleanup removes only its own handle,
        //    and new-gen watch remains active.
        // 2. A stale generation arriving after generation advanced is rejected BEFORE calling installDeviceListeners.
        let watchBackend = FakeOutputBackend()
        watchBackend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])
        let watch = DeviceWatch(backend: watchBackend)

        let delivered = OSAllocatedUnfairLock<[BackendEvent]>(initialState: [])
        let gen0ShouldAdoptEntered = DispatchSemaphore(value: 0)
        let allowGen0Commit = DispatchSemaphore(value: 0)
        let gen0Done = DispatchSemaphore(value: 0)
        let gen0Outcome = OSAllocatedUnfairLock<DeviceWatch.WatchOutcome?>(initialState: nil)
        let gen0ShouldAdoptCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = try? watch.watch(
                deviceID: 100,
                serviceGeneration: 0,
                handler: { event in
                    delivered.withLock { $0.append(event) }
                },
                shouldAdopt: {
                    let n = gen0ShouldAdoptCalls.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if n == 2 {
                        // Second call is right AFTER installDeviceListeners returned handle H0,
                        // right BEFORE commit/cleanup. Hold here while gen 1 installs H1!
                        gen0ShouldAdoptEntered.signal()
                        allowGen0Commit.wait()
                    }
                    return true
                }
            )
            gen0Outcome.withLock { $0 = outcome }
            gen0Done.signal()
        }

        XCTAssertEqual(gen0ShouldAdoptEntered.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 1)

        // Advance service generation to 1 and watch the SAME AudioObjectID (100).
        watch.advanceServiceGeneration(1)
        let gen1Outcome = try watch.watch(
            deviceID: 100,
            serviceGeneration: 1,
            handler: { event in
                delivered.withLock { $0.append(event) }
            },
            shouldAdopt: { true }
        )
        XCTAssertEqual(gen1Outcome, .watching(alive: true))
        XCTAssertEqual(
            watchBackend.activeDeviceListenerRegistrationCount,
            2,
            "Both H0 and H1 temporarily coexist in the backend without overwriting each other"
        )

        // Emit an event while BOTH H0 and H1 are registered in the backend: MUST NOT double-deliver!
        XCTAssertEqual(watchBackend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100), 2)
        XCTAssertEqual(
            delivered.withLock { $0 },
            [.deviceIsAliveChanged(100)],
            "Stale H0 must not forward events once superseded by generation 1 (no doubled notifications)"
        )

        // Release old gen 0 to finish and remove ONLY its own handle H0.
        allowGen0Commit.signal()
        XCTAssertEqual(gen0Done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(gen0Outcome.withLock { $0 }, .superseded)
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 1)
        XCTAssertTrue(watch.isWatching(deviceID: 100, serviceGeneration: 1))

        // Gen 1's handle H1 still delivers events once.
        XCTAssertEqual(watchBackend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100), 1)
        XCTAssertEqual(
            delivered.withLock { $0 },
            [.deviceIsAliveChanged(100), .sampleRateChanged(100)]
        )

        // Stale generation 0 arriving now must be rejected BEFORE calling installDeviceListeners.
        let attemptsBeforeStale = watchBackend.deviceListenerAttemptCount
        let staleOutcome = try watch.watch(
            deviceID: 100,
            serviceGeneration: 0,
            handler: { event in
                delivered.withLock { $0.append(event) }
            },
            shouldAdopt: { true }
        )
        XCTAssertEqual(staleOutcome, .superseded)
        XCTAssertEqual(
            watchBackend.deviceListenerAttemptCount,
            attemptsBeforeStale,
            "Stale generation must be rejected before calling installDeviceListeners"
        )
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 1)

        // Even after clear() with no active watch, stale generation 0 is STILL rejected before installing.
        watch.clear()
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 0)
        let staleAfterClear = try watch.watch(
            deviceID: 100,
            serviceGeneration: 0,
            handler: { _ in },
            shouldAdopt: { true }
        )
        XCTAssertEqual(staleAfterClear, .superseded)
        XCTAssertEqual(watchBackend.deviceListenerAttemptCount, attemptsBeforeStale)
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(watchBackend.deviceListenerInstallCount, 2)
        XCTAssertEqual(watchBackend.deviceListenerRemoveCount, 2)
        XCTAssertTrue(watchBackend.duplicateDeviceListenerRemovalHandles.isEmpty)
        XCTAssertTrue(watchBackend.duplicateDeviceListenerInstallIDs.isEmpty)
    }

    // MARK: - Unconditional Nonblocking Pull Swap & Forced Interleavings

    func testReplacePullNeverWaitsOnControlQueueDuringForcedStreamEventAndRebuildInterleavings() {
        BlackHoleOutput.resetResourceHighWaterMarks()
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 5)
        let routerQueue = DispatchQueue(label: "test.router.lockorder")
        let routerQueueKey = DispatchSpecificKey<UInt8>()
        routerQueue.setSpecific(key: routerQueueKey, value: 1)

        let enterStreamEventSem = DispatchSemaphore(value: 0)
        let releaseStreamEventSem = DispatchSemaphore(value: 0)
        let shouldBlockNextStreamEvent = OSAllocatedUnfairLock<Bool>(initialState: false)
        let streamEventLog = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])

        output.onStreamEvent = { event in
            streamEventLog.withLock { $0.append(event) }
            let blockNow = shouldBlockNextStreamEvent.withLock { flag -> Bool in
                guard flag else { return false }
                flag = false
                return true
            }
            if blockNow {
                // Simulate BlackHoleOutput.controlQueue about to enter routerQueue while
                // another thread already holds routerQueue and calls output.replacePull!
                enterStreamEventSem.signal()
                _ = releaseStreamEventSem.wait(timeout: .now() + .seconds(10))
            }
            if DispatchQueue.getSpecific(key: routerQueueKey) == nil {
                routerQueue.sync {
                    if case .willStop = event {
                        output.replacePull(nil)
                    }
                }
            }
        }

        // Case 1: Force AB-BA hazard during drain `.willStart(onDevice: false)` BEFORE device starts
        // (this exact window previously fell back to `controlQueue.sync`!).
        shouldBlockNextStreamEvent.withLock { $0 = true }
        let pullACount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let pullBCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        output.replacePull { samples, frames, format in
            pullACount.withLock { $0 += 1 }
            memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
        }
        // Wait until BlackHoleOutput.controlQueue is inside `emitStreamEvent(.willStart(onDevice: false))`
        // and about to acquire `routerQueue.sync`.
        XCTAssertEqual(enterStreamEventSem.wait(timeout: .now() + .seconds(10)), .success)

        // Hold `routerQueue.sync` while calling `output.replacePull` (swap A -> B -> nil) and release
        // `BlackHoleOutput.controlQueue` ONLY AFTER `routerQueue.sync` finishes!
        // If `replacePull` waited on `controlQueue`, this would deadlock immediately.
        let routerSwapDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            routerQueue.sync {
                // Let `controlQueue` advance straight onto `routerQueue.sync` while we hold it.
                releaseStreamEventSem.signal()
                usleep(10_000)
                output.replacePull { samples, frames, format in
                    pullBCount.withLock { $0 += 1 }
                    memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
                }
                output.replacePull(nil)
            }
            routerSwapDone.signal()
        }
        XCTAssertEqual(
            routerSwapDone.wait(timeout: .now() + .seconds(10)),
            .success,
            "Router-originated replacePull while drain stream event holds controlQueue must never deadlock"
        )

        // Case 2: Force AB-BA hazard during device rebuild (.willStop -> drain -> .willStart(onDevice: true)).
        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .running })

        routerQueue.sync {
            output.replacePull { samples, frames, format in
                pullACount.withLock { $0 += 1 }
                memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
            }
        }
        XCTAssertTrue(waitUntil { pullACount.withLock { $0 >= 2 } })

        // Trigger sample-rate rebuild and hold at `.willStop` right before `routerQueue.sync`.
        shouldBlockNextStreamEvent.withLock { $0 = true }
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 44_100)])
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        XCTAssertEqual(enterStreamEventSem.wait(timeout: .now() + .seconds(10)), .success)

        let rebuildSwapDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            routerQueue.sync {
                releaseStreamEventSem.signal()
                usleep(10_000)
                // Simultaneous route switch + unregister during rebuild!
                output.replacePull { samples, frames, format in
                    pullBCount.withLock { $0 += 1 }
                    memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
                }
                output.replacePull(nil)
            }
            rebuildSwapDone.signal()
        }
        XCTAssertEqual(
            rebuildSwapDone.wait(timeout: .now() + .seconds(10)),
            .success,
            "Router-originated replacePull colliding with device rebuild must never deadlock"
        )

        XCTAssertTrue(waitUntil { output.state == .running && output.metricsSnapshot().deviceSampleRate == 44_100 })

        // Case 3: Concurrent randomized stress of route swap, drain transition, rebuild, and unregister.
        let stopStress = OSAllocatedUnfairLock<Bool>(initialState: false)
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            var iter = 0
            while !stopStress.withLock({ $0 }) {
                iter += 1
                routerQueue.sync {
                    if iter % 3 == 0 {
                        output.replacePull(nil)
                    } else {
                        output.replacePull { samples, frames, format in
                            memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
                        }
                    }
                }
                usleep(2_000)
            }
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            var rate: Double = 48_000
            for i in 0..<25 {
                rate = (i % 2 == 0) ? 48_000 : 44_100
                backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: rate)])
                backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
                usleep(8_000)
            }
            stopStress.withLock { $0 = true }
        }

        XCTAssertEqual(
            group.wait(timeout: .now() + .seconds(10)),
            .success,
            "Simultaneous route swap, rebuild, drain, and unregister must complete deadlock-free"
        )

        output.detachPullAndWait()
        output.stopAndWait(token: 2)
        let counters = BlackHoleOutput.resourceCounters()
        XCTAssertEqual(counters.installedPulls, 0)
        XCTAssertEqual(counters.runningOutputUnits, 0)
        XCTAssertLessThanOrEqual(counters.maxInstalledPulls, 1)
        XCTAssertLessThanOrEqual(counters.maxRunningOutputUnits, 1)
    }

    func testStandaloneDetachPullAndWaitSynchronouslyStopsDrainAndEmitsWillStop() {
        let backend = FakeOutputBackend()
        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 5)
        let events = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let drainPulls = OSAllocatedUnfairLock<Int>(initialState: 0)

        output.onStreamEvent = { event in
            events.withLock { $0.append(event) }
        }

        output.replacePull { samples, frames, format in
            drainPulls.withLock { $0 += 1 }
            memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
        }
        XCTAssertTrue(waitUntil { drainPulls.withLock { $0 >= 3 } })

        // Explicit standalone synchronous drain teardown must emit `.willStop` BEFORE returning.
        output.detachPullAndWait()
        XCTAssertEqual(events.withLock { $0.last }, .willStop)
        let countAfter = drainPulls.withLock { $0 }
        usleep(30_000)
        XCTAssertEqual(drainPulls.withLock { $0 }, countAfter)
    }
}
