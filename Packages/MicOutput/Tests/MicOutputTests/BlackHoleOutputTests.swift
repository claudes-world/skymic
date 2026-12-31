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
    let openedLifetimeID: UInt64?

    private let rtState: SendableRTStateRef
    private let readBackOverride: AudioObjectID?
    private let postStartReadBackOverride: AudioObjectID?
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
        openedLifetimeID: UInt64? = nil,
        readBackOverride: AudioObjectID? = nil,
        postStartReadBackOverride: AudioObjectID? = nil,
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
        self.openedLifetimeID = openedLifetimeID
        self.rtState = rtState
        self.readBackOverride = readBackOverride
        self.postStartReadBackOverride = postStartReadBackOverride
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
        if lock.withLock({ $0.started }), let postStartReadBackOverride {
            return postStartReadBackOverride
        }
        return readBackOverride ?? deviceID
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

    func stopRenderCallbacks() {
        let timer: DispatchSourceTimer? = lock.withLock { state in
            let t = state.ioTimer
            state.ioTimer = nil
            return t
        }
        if let timer {
            timer.setEventHandler {}
            timer.cancel()
            ioQueue.sync {}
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
    enum AtomicBackendEvent: Sendable {
        case none
        case system(BackendEvent)
        case device(BackendEvent, deviceID: AudioObjectID)
    }

    private struct FakeDeviceRegistration: @unchecked Sendable {
        let handle: DeviceListenerRegistration
        let handler: @Sendable (BackendEvent) -> Void
    }

    private struct State: @unchecked Sendable {
        var devices: [AudioDeviceDescriptor] = []
        var nextMutationID: UInt64 = 1
        var currentLifetime: (id: UInt64, deviceID: AudioObjectID)? = nil
        var beforeWorldEventDeliveryHook: (@Sendable (UInt64) -> Void)? = nil
        var systemHandler: (@Sendable (BackendEvent) -> Void)?
        var invalidateSystemListenersOnServiceRestart = false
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
        var atomicSystemListenerInstalledObserver: (@Sendable (UInt64) -> Void)? = nil
        var deviceListenerHook: (@Sendable (AudioObjectID, Int) throws -> Void)? = nil
        var postDeviceListenerInstallHook: (@Sendable (DeviceListenerRegistration) -> Void)? = nil
        var removeDeviceListenerHook: (@Sendable (DeviceListenerRegistration) -> Void)? = nil
        var findDeviceMainThreadChecks: [Bool] = []
        var isDeviceAliveCallCount = 0
        var isDeviceAliveHook: (@Sendable (AudioObjectID, Int) -> Void)? = nil
        var isDeviceAliveResultHook: (@Sendable (AudioObjectID, Bool) -> Void)? = nil
        var atomicIsDeviceAliveObserver: (@Sendable (AudioObjectID, Bool, UInt64?, UInt64) -> Void)? = nil
        var openUnitMainThreadChecks: [Bool] = []
        var openUnitCallCount = 0
        var activeOpenUnitCalls = 0
        var maxConcurrentOpenUnitCalls = 0
        var openedUnits: [FakeOutputUnit] = []
        var readBackOverride: AudioObjectID? = nil
        var postStartReadBackOverride: AudioObjectID? = nil
        var uidReadBackOverride: String? = nil
        var startError: Error? = nil
        var findDeviceCallCount = 0
        var findDeviceHook: (@Sendable (Int) -> Void)? = nil
        var findDeviceResultHook: (@Sendable (AudioDeviceDescriptor?) -> Void)? = nil
        var atomicFindDeviceObserver: (@Sendable (AudioDeviceDescriptor?, UInt64?, UInt64) -> Void)? = nil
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

    func setPostStartReadBackOverride(_ id: AudioObjectID?) {
        lock.withLock { $0.postStartReadBackOverride = id }
    }

    func setInvalidateSystemListenersOnServiceRestart(_ enabled: Bool) {
        lock.withLock { $0.invalidateSystemListenersOnServiceRestart = enabled }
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

    /// Invoked atomically inside `FakeOutputBackend.lock` at the exact instant `findDevice`
    /// reads `state.devices`, carrying `(descriptor, observedLifetimeID, nowNs)`.
    func setAtomicFindDeviceObserver(_ observer: (@Sendable (AudioDeviceDescriptor?, UInt64?, UInt64) -> Void)?) {
        lock.withLock { $0.atomicFindDeviceObserver = observer }
    }

    func setIsDeviceAliveHook(_ hook: (@Sendable (AudioObjectID, Int) -> Void)?) {
        lock.withLock { $0.isDeviceAliveHook = hook }
    }

    func setIsDeviceAliveResultHook(_ hook: (@Sendable (AudioObjectID, Bool) -> Void)?) {
        lock.withLock { $0.isDeviceAliveResultHook = hook }
    }

    /// Invoked atomically inside `FakeOutputBackend.lock` at the exact instant `isDeviceAlive`
    /// reads `state.devices`, carrying `(deviceID, alive, observedLifetimeID, nowNs)`.
    func setAtomicIsDeviceAliveObserver(_ observer: (@Sendable (AudioObjectID, Bool, UInt64?, UInt64) -> Void)?) {
        lock.withLock { $0.atomicIsDeviceAliveObserver = observer }
    }

    /// Invoked atomically inside `FakeOutputBackend.lock` right as `installSystemListeners`
    /// activates the new system handler, carrying `nowNs`.
    func setAtomicSystemListenerInstalledObserver(_ observer: (@Sendable (UInt64) -> Void)?) {
        lock.withLock { $0.atomicSystemListenerInstalledObserver = observer }
    }

    var isCurrentRequiredDeviceValid: Bool {
        lock.withLock { state in
            guard let d = state.devices.first(where: { $0.uid == BlackHoleOutput.requiredDeviceUID }) else {
                return false
            }
            return d.isAlive && d.outputChannels >= 2 && d.sampleRate > 0 && d.streamFormatValid
        }
    }

    private static let worldMutationThreadKey = "do.claude.skymic.test.activeWorldMutationID"

    /// Returns the `mutationID` currently delivering its event on this thread (if any),
    /// allowing the audit log to bind synchronous `BlackHoleOutput.enqueueBackendEvent`
    /// acceptance ordering to the exact world mutation.
    static var currentDeliveringWorldMutationID: UInt64? {
        Thread.current.threadDictionary[worldMutationThreadKey] as? UInt64
    }

    /// Optional hook executed AFTER `state.devices` + lifetime attribution commit and AFTER
    /// releasing `FakeOutputBackend.lock`, immediately BEFORE delivering the snapshotted
    /// backend event handlers. Allows deterministic tests to exercise the production gap
    /// where a worker observes the mutated device before event delivery.
    func setBeforeWorldEventDeliveryHook(_ hook: (@Sendable (UInt64) -> Void)?) {
        lock.withLock { $0.beforeWorldEventDeliveryHook = hook }
    }

    /// Atomically mutates `state.devices`, attributes the new lifetime under `FakeOutputBackend.lock`,
    /// snapshots the target handlers, releases `FakeOutputBackend.lock`, then delivers the event
    /// outside the lock and records completion against the unique `mutationID`.
    /// This preserves the real Core Audio interleaving where a worker can observe a post-mutation
    /// device (or even commit `.running`) before the HAL notification is enqueued.
    @discardableResult
    func mutateWorldAtomically(
        devices: [AudioDeviceDescriptor],
        event: AtomicBackendEvent,
        beginLedger: @Sendable (_ mutationID: UInt64, _ startNs: UInt64, _ delivered: Bool) -> (lifetimeID: UInt64?, deviceID: AudioObjectID?),
        endLedger: @Sendable (_ mutationID: UInt64, _ endNs: UInt64) -> Void
    ) -> Int {
        struct PreparedDelivery: @unchecked Sendable {
            let mutationID: UInt64
            let systemHandler: (@Sendable (BackendEvent) -> Void)?
            let deviceHandlers: [@Sendable (BackendEvent) -> Void]
            let deliveredCount: Int
            let beforeDeliveryHook: (@Sendable (UInt64) -> Void)?
        }

        let prepared: PreparedDelivery = lock.withLock { state in
            let mutationID = state.nextMutationID
            state.nextMutationID &+= 1
            if state.nextMutationID == 0 {
                state.nextMutationID = 1
            }

            state.devices = devices
            let systemHandler: (@Sendable (BackendEvent) -> Void)?
            let deviceHandlers: [@Sendable (BackendEvent) -> Void]
            let deliveredCount: Int
            switch event {
            case .none:
                systemHandler = nil
                deviceHandlers = []
                deliveredCount = 0
            case .system:
                systemHandler = state.systemHandler
                deviceHandlers = []
                deliveredCount = systemHandler != nil ? 1 : 0
            case .device(_, let devID):
                systemHandler = nil
                deviceHandlers = state.deviceRegistrations.values
                    .filter { $0.handle.deviceID == devID }
                    .map(\.handler)
                deliveredCount = deviceHandlers.count
            }

            let startNs = DispatchTime.now().uptimeNanoseconds
            let nextLife = beginLedger(mutationID, startNs, deliveredCount > 0)
            if let lid = nextLife.lifetimeID, let devID = nextLife.deviceID {
                state.currentLifetime = (lid, devID)
            } else {
                state.currentLifetime = nil
            }

            return PreparedDelivery(
                mutationID: mutationID,
                systemHandler: systemHandler,
                deviceHandlers: deviceHandlers,
                deliveredCount: deliveredCount,
                beforeDeliveryHook: state.beforeWorldEventDeliveryHook
            )
        }

        prepared.beforeDeliveryHook?(prepared.mutationID)

        let threadDict = Thread.current.threadDictionary
        let previousMutationID = threadDict[Self.worldMutationThreadKey]
        threadDict[Self.worldMutationThreadKey] = prepared.mutationID
        defer {
            if let previousMutationID {
                threadDict[Self.worldMutationThreadKey] = previousMutationID
            } else {
                threadDict.removeObject(forKey: Self.worldMutationThreadKey)
            }
        }

        switch event {
        case .none:
            break
        case .system(let ev):
            prepared.systemHandler?(ev)
        case .device(let ev, _):
            for h in prepared.deviceHandlers {
                h(ev)
            }
        }

        let endNs = DispatchTime.now().uptimeNanoseconds
        endLedger(prepared.mutationID, endNs)
        return prepared.deliveredCount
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

    func setPostDeviceListenerInstallHook(_ hook: (@Sendable (DeviceListenerRegistration) -> Void)?) {
        lock.withLock { $0.postDeviceListenerInstallHook = hook }
    }

    func setRemoveDeviceListenerHook(_ hook: (@Sendable (DeviceListenerRegistration) -> Void)?) {
        lock.withLock { $0.removeDeviceListenerHook = hook }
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
        let handler: (@Sendable (BackendEvent) -> Void)? = lock.withLock { state in
            let current = state.systemHandler
            if state.invalidateSystemListenersOnServiceRestart, event == .audioServiceRestarted {
                state.systemHandler = nil
            }
            return current
        }
        guard let handler else { return false }
        willDeliver?()
        handler(event)
        return true
    }

    @discardableResult
    func emitDeviceEvent(_ event: BackendEvent, deviceID: AudioObjectID) -> Int {
        let handlers = snapshotDeviceHandlers(deviceID: deviceID)
        for handler in handlers {
            handler(event)
        }
        return handlers.count
    }

    func snapshotDeviceHandlers(deviceID: AudioObjectID) -> [@Sendable (BackendEvent) -> Void] {
        lock.withLock { state in
            state.deviceRegistrations.values
                .filter { $0.handle.deviceID == deviceID }
                .map(\.handler)
        }
    }

    // MARK: - OutputBackend

    func findDevice(exactUID: String) -> AudioDeviceDescriptor? {
        findDevice(orderedUIDs: [exactUID])
    }

    func findDevice(orderedUIDs: [String]) -> AudioDeviceDescriptor? {
        let isMain = Thread.isMainThread
        let (callIndex, hook) = lock.withLock { state -> (Int, (@Sendable (Int) -> Void)?) in
            state.findDeviceMainThreadChecks.append(isMain)
            state.findDeviceCallCount += 1
            return (state.findDeviceCallCount, state.findDeviceHook)
        }
        hook?(callIndex)
        let (result, resultHook) = lock.withLock { state -> (AudioDeviceDescriptor?, (@Sendable (AudioDeviceDescriptor?) -> Void)?) in
            let desc = KnownOutputDevices.selectPreferred(from: state.devices, orderedUIDs: orderedUIDs)
            if let observer = state.atomicFindDeviceObserver {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let observedLID: UInt64? = {
                    guard let desc, desc.isAlive,
                          let cur = state.currentLifetime, cur.deviceID == desc.deviceID else {
                        return nil
                    }
                    return cur.id
                }()
                observer(desc, observedLID, nowNs)
            }
            return (desc, state.findDeviceResultHook)
        }
        resultHook?(result)
        return result
    }

    func isDeviceAlive(deviceID: AudioObjectID) -> Bool {
        let (callIndex, hook) = lock.withLock { state -> (Int, (@Sendable (AudioObjectID, Int) -> Void)?) in
            state.isDeviceAliveCallCount += 1
            return (state.isDeviceAliveCallCount, state.isDeviceAliveHook)
        }
        hook?(deviceID, callIndex)
        let (alive, resultHook) = lock.withLock { state -> (Bool, (@Sendable (AudioObjectID, Bool) -> Void)?) in
            let isAlive = state.devices.first { $0.deviceID == deviceID }?.isAlive ?? false
            if let observer = state.atomicIsDeviceAliveObserver {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let observedLID: UInt64? = (isAlive && state.currentLifetime?.deviceID == deviceID)
                    ? state.currentLifetime?.id
                    : nil
                observer(deviceID, isAlive, observedLID, nowNs)
            }
            return (isAlive, state.isDeviceAliveResultHook)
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
            let openedLifetimeID: UInt64?
            let readBackOverride: AudioObjectID?
            let postStartReadBackOverride: AudioObjectID?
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
            let openedLID: UInt64? = (device.isAlive && state.currentLifetime?.deviceID == device.deviceID)
                ? state.currentLifetime?.id
                : nil
            return OpenConfig(
                callIndex: callIndex,
                openedLifetimeID: openedLID,
                readBackOverride: state.readBackOverride,
                postStartReadBackOverride: state.postStartReadBackOverride,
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
            openedLifetimeID: config.openedLifetimeID,
            readBackOverride: config.readBackOverride,
            postStartReadBackOverride: config.postStartReadBackOverride,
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
            if let observer = state.atomicSystemListenerInstalledObserver {
                observer(DispatchTime.now().uptimeNanoseconds)
            }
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
        let (registration, postHook): (DeviceListenerRegistration, (@Sendable (DeviceListenerRegistration) -> Void)?) = lock.withLock { state in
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
            return (registration, state.postDeviceListenerInstallHook)
        }
        postHook?(registration)
        return registration
    }

    func removeDeviceListeners(_ registration: DeviceListenerRegistration) {
        let removeHook = lock.withLock { $0.removeDeviceListenerHook }
        removeHook?(registration)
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

internal var isSlowMachine: Bool {
    ProcessInfo.processInfo.environment["SKYMIC_SLOW_MACHINE"] == "1"
}

internal func waitUntil(
    timeout: TimeInterval = 15.0,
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
        let concrete = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogNowNs: { 10_000_000_000 },
            preferredRecheckIntervalNs: 60_000_000_000
        )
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        // Structural non-blocking is proven because `allowOpenReturn` is only signaled afterward;
        // widen the wall-clock sanity bound on slow/busy runners where thread scheduling can pause >250 ms.
        XCTAssertLessThan(replaceElapsedS, isSlowMachine ? 5.0 : 0.25, "replacePull must not hang while openUnit is blocked (elapsed: \(replaceElapsedS)s)")
        XCTAssertTrue(waitUntil { pull2Count.withLock { $0 >= 3 } })
        _ = output.levelDBFS
        _ = output.metricsSnapshot()

        // 4. setRunning(false) returns at once and updates state to .stopped immediately while open is still blocked.
        let stopStartNs = DispatchTime.now().uptimeNanoseconds
        output.setRunning(false, token: 2)
        let stopElapsedS = Double(DispatchTime.now().uptimeNanoseconds - stopStartNs) / 1_000_000_000.0
        // Structural non-blocking is proven because `allowOpenReturn` is only signaled afterward;
        // widen the wall-clock sanity bound on slow/busy runners where thread scheduling can pause >50 ms.
        XCTAssertLessThan(stopElapsedS, isSlowMachine ? 5.0 : 0.05, "setRunning(false) must return immediately (elapsed: \(stopElapsedS)s)")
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(openEntered.wait(timeout: .now() + 10), .success)

        output.setRunning(false, token: 2)
        XCTAssertEqual(output.state, .stopped)

        allowOpenReturn.signal()
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })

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
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        // Detaching pull cancels & quiesces drain before returning.
        output.replacePull(nil)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        output.replacePull(nil)
        XCTAssertEqual(streamEvents.withLock { $0.last }, .willStop)
        output.stopAndWait(token: 2)
    }

    func testOnStateAndOnDeviceReturnedCanReenterOutputWithoutDeadlock() {
        let backend = FakeOutputBackend()
        backend.setDevices([])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        // Continuity across real drain->device handoff is a real-time requirement locally (<= 100 ms);
        // widen on SKYMIC_SLOW_MACHINE=1 because shared CI runners can pause threads >100 ms.
        let maxGapBudgetMs = isSlowMachine ? 2_000.0 : 100.0
        print(String(format: "OUTPUT_START_HANDOFF_GAP_PROOF maxGapMs=%.2f budgetMs=%.1f slow=%@", measuredMaxGapMs, maxGapBudgetMs, isSlowMachine ? "true" : "false"))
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        backend.setDeviceListenerHook { _, _ in
            listenerHookEntered.signal()
            allowListenerHookReturn.wait()
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)

        output.setRunning(true, token: 1)
        XCTAssertEqual(listenerHookEntered.wait(timeout: .now() + 10), .success)

        output.setRunning(false, token: 2)
        allowListenerHookReturn.signal()

        XCTAssertTrue(waitUntil(timeout: 10.0) { output.testingIsQuiescent })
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100], "Enumerated dead device retains liveness watch until disappearance or stop")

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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100], "Enumerated dead device retains liveness watch")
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])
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
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }

        output.setRunning(true, token: 1)

        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(waitUntil(timeout: 10.0) { output.testingIsQuiescent })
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200], "Enumerated dead B retains its liveness watch until replaced or removed")
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)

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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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
        XCTAssertTrue(waitUntil { backend.activeDeviceListenerIDs == [200] && backend.isDeviceAliveCallCount >= 2 })
        usleep(30_000)
        XCTAssertEqual(returnedCount.withLock { $0 }, 0, "Dead B caught by post-install liveness read must not fire onDeviceReturned")
        XCTAssertEqual(backend.deviceListenerInstallCount, 2)
        XCTAssertEqual(backend.deviceListenerRemoveCount, 1)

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

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

        // 3. Receiver starts token 2 while old gen-0 install is still blocked.
        output.setRunning(true, token: 2)
        XCTAssertEqual(token2StartingObserved.wait(timeout: .now() + 10), .success)

        // 4. Old-generation installation finishes late and cleans up ONLY its own registration.
        allowOldInstallFinish.signal()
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

        // Now verify single-owner DeviceWatch + ListenerResource directly (R1 + R3):
        // 1. Overlapping old-gen install paused after backend registration so BOTH registrations
        //    exist in the backend simultaneously for deviceID 100: emitting an event MUST deliver
        //    ONCE (no doubled notifications), stale cleanup removes only its own handle, and
        //    new-gen watch remains active.
        // 2. A stale generation arriving after generation advanced is rejected BEFORE installing.
        // 3. Stop/clear while an install is in flight still blocks a duplicate install on the same
        //    target until the original finishes cleanup.
        let watchBackend = FakeOutputBackend()
        watchBackend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true)])
        let watch = DeviceWatch()
        let delivered = OSAllocatedUnfairLock<[BackendEvent]>(initialState: [])

        let targetGen0 = WatchTarget(deviceID: 100, serviceGeneration: 0)
        guard let gen0Flag = watch.beginInstall(attemptID: 1, target: targetGen0) else {
            XCTFail("Expected gen-0 beginInstall to succeed")
            return
        }
        let reg0 = try watchBackend.installDeviceListeners(deviceID: 100, serviceGeneration: 0) { event in
            guard gen0Flag.withLock({ $0 }) else { return }
            delivered.withLock { $0.append(event) }
        }
        let res0 = ListenerResource(
            target: targetGen0,
            registration: reg0,
            backend: watchBackend,
            forwardingEnabled: gen0Flag
        )
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 1)

        // Advance service generation to 1 while gen-0 install is still in flight; install gen-1 on SAME ID 100.
        watch.advanceServiceGeneration(1)
        let targetGen1 = WatchTarget(deviceID: 100, serviceGeneration: 1)
        guard let gen1Flag = watch.beginInstall(attemptID: 2, target: targetGen1) else {
            XCTFail("Expected gen-1 beginInstall to succeed")
            return
        }
        let reg1 = try watchBackend.installDeviceListeners(deviceID: 100, serviceGeneration: 1) { event in
            guard gen1Flag.withLock({ $0 }) else { return }
            delivered.withLock { $0.append(event) }
        }
        let res1 = ListenerResource(
            target: targetGen1,
            registration: reg1,
            backend: watchBackend,
            forwardingEnabled: gen1Flag
        )
        XCTAssertTrue(watch.finishInstall(attemptID: 2, target: targetGen1, resource: res1, adopt: true))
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

        // Stale gen-0 finishes and cleans up ONLY its own handle H0 (never adopted, never touches H1).
        XCTAssertFalse(watch.finishInstall(attemptID: 1, target: targetGen0, resource: res0, adopt: false))
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 1)
        XCTAssertTrue(watch.isWatching(deviceID: 100, serviceGeneration: 1))

        // Gen 1's handle H1 still delivers events once.
        XCTAssertEqual(watchBackend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100), 1)
        XCTAssertEqual(
            delivered.withLock { $0 },
            [.deviceIsAliveChanged(100), .sampleRateChanged(100)]
        )

        // Stale generation 0 arriving now is rejected BEFORE installing.
        XCTAssertNil(watch.beginInstall(attemptID: 3, target: targetGen0))
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 1)

        // Clear installed watch, then verify stop/clear during an in-flight install blocks a duplicate install.
        watch.clearInstalled()
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertNil(watch.beginInstall(attemptID: 4, target: targetGen0))

        guard let inFlightFlag = watch.beginInstall(attemptID: 5, target: targetGen1) else {
            XCTFail("Expected fresh gen-1 beginInstall after clear")
            return
        }
        // Clear (simulating stop) while attempt 5 is still in flight: a subsequent start on the SAME
        // target must be blocked until attempt 5 finishes cleanup.
        watch.clearInstalled()
        XCTAssertTrue(watch.hasInFlightInstall(for: targetGen1))
        XCTAssertNil(watch.beginInstall(attemptID: 6, target: targetGen1))

        let reg2 = try watchBackend.installDeviceListeners(deviceID: 100, serviceGeneration: 1) { event in
            guard inFlightFlag.withLock({ $0 }) else { return }
            delivered.withLock { $0.append(event) }
        }
        let res2 = ListenerResource(
            target: targetGen1,
            registration: reg2,
            backend: watchBackend,
            forwardingEnabled: inFlightFlag
        )
        XCTAssertFalse(watch.finishInstall(attemptID: 5, target: targetGen1, resource: res2, adopt: false))
        XCTAssertFalse(watch.hasInFlightInstall(for: targetGen1))
        XCTAssertEqual(watchBackend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(watchBackend.deviceListenerInstallCount, 3)
        XCTAssertEqual(watchBackend.deviceListenerRemoveCount, 3)
        XCTAssertTrue(watchBackend.duplicateDeviceListenerRemovalHandles.isEmpty)
        XCTAssertTrue(watchBackend.duplicateDeviceListenerInstallIDs.isEmpty)
    }

    func testStartTokenUpdateDuringRunningLossDetachDoesNotSwallowDeviceMissingOrTransitionToStarting() {
        enum LossScenario: String, CaseIterable {
            case serviceRestartAbsent
            case serviceRestartWithReplacement
            case deviceListRemoved
            case deviceIsAliveFalse
            case stopDuringServiceRestartDetach
        }

        for scenario in LossScenario.allCases {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

            let runningObserved = DispatchSemaphore(value: 0)
            let willStopEntered = DispatchSemaphore(value: 0)
            let allowWillStopReturn = DispatchSemaphore(value: 0)
            let armWillStopGate = OSAllocatedUnfairLock<Bool>(initialState: false)
            let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
            let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let returnedSem = DispatchSemaphore(value: 0)
            let streamBalanceViolation = OSAllocatedUnfairLock<String?>(initialState: nil)
            let streamActive = OSAllocatedUnfairLock<Bool>(initialState: false)
            let willStopCount = OSAllocatedUnfairLock<Int>(initialState: 0)

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
            output.onState = { token, state in
                observations.withLock { $0.append(StateObservation(token: token, state: state)) }
                if token == 1 && state == .running {
                    runningObserved.signal()
                }
            }
            output.onDeviceReturned = {
                returnedCount.withLock { $0 += 1 }
                returnedSem.signal()
            }
            output.onStreamEvent = { event in
                switch event {
                case .willStart:
                    streamActive.withLock { active in
                        if active {
                            streamBalanceViolation.withLock { $0 = "double willStart (\(scenario.rawValue))" }
                        }
                        active = true
                    }
                case .willStop:
                    willStopCount.withLock { $0 += 1 }
                    streamActive.withLock { active in
                        if !active {
                            streamBalanceViolation.withLock { $0 = "unmatched willStop (\(scenario.rawValue))" }
                        }
                        active = false
                    }
                    let shouldBlock = armWillStopGate.withLock { armed -> Bool in
                        guard armed else { return false }
                        armed = false
                        return true
                    }
                    if shouldBlock {
                        willStopEntered.signal()
                        allowWillStopReturn.wait()
                    }
                }
            }

            output.setRunning(true, token: 1)
            XCTAssertEqual(runningObserved.wait(timeout: .now() + 15), .success, "scenario=\(scenario.rawValue)")
            XCTAssertEqual(backend.openUnitCallCount, 1)

            // Gate inside `.willStop` during running-unit loss teardown (the exact Seq 160 window).
            armWillStopGate.withLock { $0 = true }
            switch scenario {
            case .serviceRestartAbsent, .stopDuringServiceRestartDetach:
                backend.setDevices([])
                backend.emitSystemEvent(.audioServiceRestarted)
            case .serviceRestartWithReplacement:
                backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
                backend.emitSystemEvent(.audioServiceRestarted)
            case .deviceListRemoved:
                backend.setDevices([])
                backend.emitSystemEvent(.deviceListChanged)
            case .deviceIsAliveFalse:
                backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false, sampleRate: 48_000)])
                backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100)
            }

            XCTAssertEqual(willStopEntered.wait(timeout: .now() + 15), .success, "scenario=\(scenario.rawValue)")

            // Concurrent token 2 arrives WHILE controlQueue is detaching the lost running unit.
            if scenario == .stopDuringServiceRestartDetach {
                output.setRunning(false, token: 2)
            } else {
                output.setRunning(true, token: 2)
            }

            allowWillStopReturn.signal()
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent }, "scenario=\(scenario.rawValue)")

            if scenario == .stopDuringServiceRestartDetach {
                XCTAssertEqual(output.state, .stopped, "scenario=\(scenario.rawValue)")
                XCTAssertEqual(
                    observations.withLock { $0 },
                    [
                        StateObservation(token: 1, state: .starting),
                        StateObservation(token: 1, state: .running),
                        StateObservation(token: 2, state: .stopped),
                    ],
                    "scenario=\(scenario.rawValue)"
                )
                XCTAssertEqual(willStopCount.withLock { $0 }, 1, "must not double-emit .willStop (\(scenario.rawValue))")
                XCTAssertEqual(returnedCount.withLock { $0 }, 0, "scenario=\(scenario.rawValue)")
            } else {
                XCTAssertEqual(output.state, .deviceMissing, "scenario=\(scenario.rawValue)")
                XCTAssertEqual(
                    observations.withLock { $0 },
                    [
                        StateObservation(token: 1, state: .starting),
                        StateObservation(token: 1, state: .running),
                        StateObservation(token: 2, state: .deviceMissing),
                    ],
                    "Concurrent keep-running token during running-loss teardown must publish (2, .deviceMissing) and NEVER swallow .deviceMissing with a spurious .running -> .starting transition (\(scenario.rawValue))"
                )
                XCTAssertEqual(
                    backend.openUnitCallCount,
                    1,
                    "Must not launch a redundant open attempt during running-loss teardown (\(scenario.rawValue))"
                )
                if scenario == .serviceRestartWithReplacement {
                    XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success, "scenario=\(scenario.rawValue)")
                    XCTAssertEqual(returnedCount.withLock { $0 }, 1, "scenario=\(scenario.rawValue)")
                    XCTAssertEqual(backend.activeDeviceListenerIDs, [200], "scenario=\(scenario.rawValue)")
                } else if scenario == .deviceIsAliveFalse {
                    XCTAssertEqual(returnedCount.withLock { $0 }, 0, "scenario=\(scenario.rawValue)")
                    XCTAssertEqual(backend.activeDeviceListenerIDs, [100], "scenario=\(scenario.rawValue)")
                } else {
                    XCTAssertEqual(returnedCount.withLock { $0 }, 0, "scenario=\(scenario.rawValue)")
                    XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty, "scenario=\(scenario.rawValue)")
                }
            }

            XCTAssertNil(streamBalanceViolation.withLock { $0 })
            output.stopAndWait(token: 3)
            XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
            XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
            XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
        }
    }

    func testStartTokenUpdateWhileSecondQueuedEventTriggersRebuildDoesNotPrematurelyPublishRunning() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let initialRunning = DispatchSemaphore(value: 0)
        let event0FindEntered = DispatchSemaphore(value: 0)
        let allowEvent0Find = DispatchSemaphore(value: 0)
        let event2FindEntered = DispatchSemaphore(value: 0)
        let allowEvent2Find = DispatchSemaphore(value: 0)
        let rebuiltRunning = DispatchSemaphore(value: 0)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 1 && state == .running {
                initialRunning.signal()
            } else if token == 2 && state == .running && backend.openedUnits.last?.deviceSampleRate == 96_000 {
                rebuiltRunning.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(initialRunning.wait(timeout: .now() + 15), .success)

        // Intercept probe findDevice calls after initial running:
        // #1 = Event 0 (holds find while Event 1 and Event 2 are queued together)
        // #2 = Post-coalesce find for Event 1 + Event 2 (level-triggered R2 coalesces them into one fresh find)
        let ctrlFindNum = OSAllocatedUnfairLock<Int>(initialState: 0)
        backend.setFindDeviceHook { _ in
            guard BlackHoleOutput.testingCurrentWorkerAttemptID == nil else { return }
            let n = ctrlFindNum.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 1 {
                event0FindEntered.signal()
                allowEvent0Find.wait()
            } else if n == 2 {
                event2FindEntered.signal()
                allowEvent2Find.wait()
            }
        }

        // Event 0: holds controlQueue inside findDevice while we queue Event 1 and Event 2 together.
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        XCTAssertEqual(event0FindEntered.wait(timeout: .now() + 15), .success)

        // Queue Event 1 AND Event 2 back-to-back while rate is still 48 kHz.
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100)
        allowEvent0Find.signal()

        // Event 0 sees eventGen changed and drains Event 1 (which sees unchanged 48 kHz with Event 2
        // still in pendingItems), then Event 2 is popped (pendingItems is now empty!) and enters findDevice.
        XCTAssertEqual(event2FindEntered.wait(timeout: .now() + 15), .success)

        // Switch rate to 96 kHz before Event 2 reads devices, AND send token 2 keep-running update
        // while Event 2 is actively executing on controlQueue!
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 96_000)])
        output.setRunning(true, token: 2)
        allowEvent2Find.signal()

        XCTAssertEqual(rebuiltRunning.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        XCTAssertEqual(
            observations.withLock { $0 },
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 1, state: .running),
                StateObservation(token: 2, state: .starting),
                StateObservation(token: 2, state: .running),
            ],
            "Must not prematurely publish (2, .running) before Event 2 completes its rebuild check"
        )

        output.stopAndWait(token: 3)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
    }

    func testStartTokenSupersedingDuringPreOpenDeviceWatchRetainsSingleRegistrationWithoutDuplicateInstall() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 44_100, bufferFrameSize: 256)])

        let workerInstalled = DispatchSemaphore(value: 0)
        let allowWorkerAfterInstall = DispatchSemaphore(value: 0)
        let runningObserved = DispatchSemaphore(value: 0)

        let gatedWorkerInstall = OSAllocatedUnfairLock<Bool>(initialState: false)
        backend.setPostDeviceListenerInstallHook { _ in
            let first = gatedWorkerInstall.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if first {
                workerInstalled.signal()
                allowWorkerAfterInstall.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            if token == 2 && state == .running {
                runningObserved.signal()
            }
        }

        // 1. Start token 1; install worker registers reg=1 for (dev=100, gen=0) and pauses before returning.
        output.setRunning(true, token: 1)
        XCTAssertEqual(workerInstalled.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)

        // 2. Start token 2 supersedes token 1 while still `.starting` in gen=0 on the same target (100, gen=0).
        //    Under R3, token 2 must defer installing until attempt 1 finishes and cleans up reg=1,
        //    with ZERO overlapping/duplicate listener installations!
        output.setRunning(true, token: 2)
        usleep(50_000)
        XCTAssertTrue(
            backend.duplicateDeviceListenerInstallIDs.isEmpty,
            "Same-generation start-token superseding must not duplicate device listener installs while prior install is in flight"
        )
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 1)

        // 3. Release attempt 1: stale reg=1 is cleaned up (never adopted under R3), then token 2 installs
        //    a fresh watch cleanly and reaches (2, .running).
        allowWorkerAfterInstall.signal()
        XCTAssertEqual(runningObserved.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        XCTAssertTrue(
            backend.duplicateDeviceListenerInstallIDs.isEmpty,
            "Same-generation start-token superseding must not duplicate device listener installs: \(backend.duplicateDeviceListenerInstallIDs)"
        )
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 1)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])

        output.stopAndWait(token: 3)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    func testServiceRestartReusingSameIDDuringWatchReturnedDeviceDefersReturnAndKeepsNewGenWatched() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let runningObserved = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let watchInstallEntered = DispatchSemaphore(value: 0)
        let allowWatchInstall = DispatchSemaphore(value: 0)
        let returnedSem = DispatchSemaphore(value: 0)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let returnedEnqueuedNs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let systemReinstalledNs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.testingOnPublishedNotification = { notification in
            if case .deviceReturned(let enqueuedNs, _) = notification {
                returnedEnqueuedNs.withLock { $0 = enqueuedNs }
            }
        }
        output.onState = { token, state in
            if token == 1 && state == .running {
                runningObserved.signal()
            } else if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
            returnedSem.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(runningObserved.wait(timeout: .now() + 10), .success)

        // Remove device 100 so output enters `.deviceMissing`.
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(waitUntil(timeout: 10.0) { output.testingIsQuiescent })

        // Track when the post-restart system listener reinstall happens.
        backend.setSystemListenerHook { attempt in
            if attempt >= 2 {
                systemReinstalledNs.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
            }
        }

        // Gate inside watchReturnedDeviceOnControlQueue's installDeviceListeners for device 102 (gen 0).
        let gated102 = OSAllocatedUnfairLock<Bool>(initialState: false)
        backend.setDeviceListenerHook { deviceID, _ in
            guard deviceID == 102 else { return }
            let shouldGate = gated102.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if shouldGate {
                watchInstallEntered.signal()
                allowWatchInstall.wait()
            }
        }

        // Device 102 appears (gen 0) -> controlQueue starts watchReturnedDeviceOnControlQueue(102, gen 0).
        backend.setDevices([makeBlackHoleDescriptor(id: 102, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(watchInstallEntered.wait(timeout: .now() + 15), .success)

        // While watchReturnedDeviceOnControlQueue is still in gen 0, coreaudiod restarts reusing ID 102!
        backend.setDevices([makeBlackHoleDescriptor(id: 102, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.audioServiceRestarted)

        // Release the gen 0 install gate and wait for controlQueue to settle.
        allowWatchInstall.signal()
        XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        // MUST NOT have enqueued a stale gen-0 onDeviceReturned before serviceRestarted was processed,
        // MUST have fired onDeviceReturned exactly once (after post-restart gen-1 discovery & watch),
        // AND device 102 MUST remain actively watched on gen 1 (not left unwatched after daemon restart!).
        let enqNs = returnedEnqueuedNs.withLock { $0 }
        let reinstNs = systemReinstalledNs.withLock { $0 }
        XCTAssertNotNil(enqNs)
        XCTAssertNotNil(reinstNs)
        if let enqNs, let reinstNs {
            XCTAssertGreaterThanOrEqual(
                enqNs,
                reinstNs,
                "onDeviceReturned must not enqueue on stale gen-0 watch before audioServiceRestarted reinstalls listeners"
            )
        }
        XCTAssertEqual(returnedCount.withLock { $0 }, 1)
        XCTAssertEqual(
            backend.activeDeviceListenerIDs,
            [102],
            "Post-restart device 102 must remain watched on gen 1 after audioServiceRestarted"
        )

        // Verify alive-only loss of post-restart 102 is delivered to the gen-1 watch and retains it while enumerated,
        // then actual disappearance clears the watch.
        backend.setDevices([makeBlackHoleDescriptor(id: 102, isAlive: false, sampleRate: 48_000)])
        XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(102), deviceID: 102), 1)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(backend.activeDeviceListenerIDs, [102])
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertTrue(waitUntil(timeout: 15.0) { backend.activeDeviceListenerIDs.isEmpty })

        output.stopAndWait(token: 2)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    // MARK: - s4h-review –4 Gated Deterministic Regressions

    /// A superseded worker paused immediately before watching device 100 must NOT
    /// replace a newer start token's watch on replacement device 101 or fail the newer token
    /// with `.deviceMissing` while 101 is live.
    func testSupersededWorkerDoesNotReplaceNewerTokensWatchOrFailLiveReplacement() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let workerAPaused = DispatchSemaphore(value: 0)
        let allowWorkerA = DispatchSemaphore(value: 0)
        let token2Running = DispatchSemaphore(value: 0)
        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        let gated100 = OSAllocatedUnfairLock<Bool>(initialState: false)
        output.testingBeforePreOpenWatchHook = { deviceID in
            guard deviceID == 100 else { return }
            let first = gated100.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if first {
                workerAPaused.signal()
                allowWorkerA.wait()
            }
        }
        output.onState = { token, state in
            observations.withLock { $0.append(StateObservation(token: token, state: state)) }
            if token == 2 && state == .running {
                token2Running.signal()
            }
        }

        // 1. Start token 1 on device 100; pause Worker A right before watch request.
        output.setRunning(true, token: 1)
        XCTAssertEqual(workerAPaused.wait(timeout: .now() + 15), .success)

        // 2. Hardware swaps 100 -> 101 (live) and a newer start token 2 arrives.
        //    Token 2 discovers 101 and installs its watch on 101 while Worker A is still paused.
        backend.setDevices([makeBlackHoleDescriptor(id: 101, isAlive: true, sampleRate: 48_000)])
        output.setRunning(true, token: 2)
        XCTAssertTrue(
            waitUntil(timeout: 15.0, pollIntervalMs: 1) {
                backend.activeDeviceListenerIDs == [101]
            },
            "Newer start token 2 must discover and watch replacement device 101"
        )

        // 3. Release superseded Worker A: it must NEVER replace 101's watch with 100's or fail token 2!
        allowWorkerA.signal()
        XCTAssertEqual(
            token2Running.wait(timeout: .now() + 15),
            .success,
            "Token 2 must reach .running on live device 101 after superseded Worker A resumes"
        )
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        let obs = observations.withLock { $0 }
        XCTAssertFalse(
            obs.contains(StateObservation(token: 2, state: .deviceMissing)),
            "Superseded Worker A must never cause .deviceMissing for live device 101 (obs=\(obs))"
        )
        XCTAssertEqual(
            obs,
            [
                StateObservation(token: 1, state: .starting),
                StateObservation(token: 2, state: .starting),
                StateObservation(token: 2, state: .running),
            ]
        )
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 101)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [101])
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)

        output.stopAndWait(token: 3)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    /// A queued `.deviceIsAliveChanged` loss arriving after a post-install liveness
    /// read returned `true` must suppress stale `onDeviceReturned` publication, while a queued
    /// alive-change event for a still-live device must still publish the genuine return.
    func testQueuedAliveOnlyLossSuppressesStaleReturnAndSpuriousAliveEventPreservesGenuineReturn() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let initialRunning = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let alive200TrueEntered = DispatchSemaphore(value: 0)
        let allowAlive200Resume = DispatchSemaphore(value: 0)
        let alive300TrueEntered = DispatchSemaphore(value: 0)
        let allowAlive300Resume = DispatchSemaphore(value: 0)
        let returned300Sem = DispatchSemaphore(value: 0)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let gated200 = OSAllocatedUnfairLock<Bool>(initialState: false)
        let gated300 = OSAllocatedUnfairLock<Bool>(initialState: false)
        backend.setIsDeviceAliveResultHook { deviceID, alive in
            if deviceID == 200 && alive {
                let first = gated200.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if first {
                    alive200TrueEntered.signal()
                    allowAlive200Resume.wait()
                }
            } else if deviceID == 300 && alive {
                let first = gated300.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if first {
                    alive300TrueEntered.signal()
                    allowAlive300Resume.wait()
                }
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            if token == 1 && state == .running {
                initialRunning.signal()
            } else if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
            returned300Sem.signal()
        }

        // Start and reach .running on 100, then remove 100 to enter .deviceMissing.
        output.setRunning(true, token: 1)
        XCTAssertEqual(initialRunning.wait(timeout: .now() + 15), .success)
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        // Subcase A: Device 200 returns, post-install liveness reads `true`, then 200 dies with ONLY
        // `deviceIsAliveChanged(200)` queued BEFORE `onDeviceReturned` can be published.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(alive200TrueEntered.wait(timeout: .now() + 15), .success)

        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: false, sampleRate: 48_000)])
        XCTAssertEqual(
            backend.emitDeviceEvent(.deviceIsAliveChanged(200), deviceID: 200),
            1,
            "Device 200 watch must receive the alive-only loss event"
        )
        allowAlive200Resume.signal()

        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(
            returnedCount.withLock { $0 },
            0,
            "Queued alive-only loss must prevent stale onDeviceReturned publication for already-dead device 200"
        )
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200], "Enumerated dead device 200 retains liveness watch")
        XCTAssertEqual(output.state, .deviceMissing)

        // Subcase B: Device 300 returns, post-install liveness reads `true`, and a benign/spurious
        // `deviceIsAliveChanged(300)` arrives while 300 REMAINS alive -> genuine return MUST still publish!
        backend.setDevices([makeBlackHoleDescriptor(id: 300, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(alive300TrueEntered.wait(timeout: .now() + 15), .success)

        XCTAssertEqual(
            backend.emitDeviceEvent(.deviceIsAliveChanged(300), deviceID: 300),
            1
        )
        allowAlive300Resume.signal()

        XCTAssertEqual(
            returned300Sem.wait(timeout: .now() + 15),
            .success,
            "Spurious alive-change event on a still-live device 300 must not lose the genuine onDeviceReturned"
        )
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 1)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [300])

        output.stopAndWait(token: 2)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    /// If a returning device's post-install liveness check observes death and the
    /// audio service restarts with a live replacement reusing the SAME AudioObjectID before
    /// fallback discovery runs, the genuine return MUST NOT be swallowed.
    func testSameIDServiceRestartDuringFailedLivenessReadStillPublishesDeviceReturned() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let initialRunning = DispatchSemaphore(value: 0)
        let missingObserved = DispatchSemaphore(value: 0)
        let deadRead200Entered = DispatchSemaphore(value: 0)
        let allowDeadReadResume = DispatchSemaphore(value: 0)
        let returnedSem = DispatchSemaphore(value: 0)
        let token2Running = DispatchSemaphore(value: 0)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        // Kill gen-0 device 200 right during its listener installation so post-install liveness reads `false`.
        let killedGen0 = OSAllocatedUnfairLock<Bool>(initialState: false)
        backend.setDeviceListenerHook { deviceID, _ in
            guard deviceID == 200 else { return }
            let first = killedGen0.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if first {
                backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: false, sampleRate: 48_000)])
            }
        }

        // Pause right after the post-install liveness check returns `false` on gen-0 device 200.
        let pausedDeadRead = OSAllocatedUnfairLock<Bool>(initialState: false)
        backend.setIsDeviceAliveResultHook { deviceID, alive in
            guard deviceID == 200 && !alive else { return }
            let first = pausedDeadRead.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if first {
                deadRead200Entered.signal()
                allowDeadReadResume.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            if token == 1 && state == .running {
                initialRunning.signal()
            } else if token == 1 && state == .deviceMissing {
                missingObserved.signal()
            } else if token == 2 && state == .running {
                token2Running.signal()
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
            returnedSem.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(initialRunning.wait(timeout: .now() + 15), .success)
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(missingObserved.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        // Device 200 appears -> gen-0 install kills it -> post-install liveness reads `false` and pauses.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(deadRead200Entered.wait(timeout: .now() + 15), .success)

        // While paused after dead read, restart coreaudiod with a LIVE replacement reusing ID 200!
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.audioServiceRestarted)
        allowDeadReadResume.signal()

        XCTAssertEqual(
            returnedSem.wait(timeout: .now() + 15),
            .success,
            "Same-ID live replacement after service restart during failed liveness read must publish onDeviceReturned"
        )
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 1)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200])

        output.setRunning(true, token: 2)
        XCTAssertEqual(token2Running.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 200)

        output.stopAndWait(token: 3)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    /// Stop followed by start on the same target `(deviceID, serviceGeneration)`
    /// while a prior listener installation is still in flight after backend registration must
    /// NOT install a duplicate listener registration.
    func testStopFollowedByStartWhileListenerInstallInFlightDoesNotDuplicateInstall() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let installRegistered = DispatchSemaphore(value: 0)
        let allowInstallReturn = DispatchSemaphore(value: 0)
        let token3DiscoveryDone = DispatchSemaphore(value: 0)
        let allowToken3AfterDiscovery = DispatchSemaphore(value: 0)
        let collisionObserved = DispatchSemaphore(value: 0)
        let token3Running = DispatchSemaphore(value: 0)

        let gatedFirstInstall = OSAllocatedUnfairLock<Bool>(initialState: false)
        backend.setPostDeviceListenerInstallHook { reg in
            guard reg.deviceID == 100 else { return }
            let first = gatedFirstInstall.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if first {
                installRegistered.signal()
                allowInstallReturn.wait()
            }
        }

        let gateToken3Discovery = OSAllocatedUnfairLock<Bool>(initialState: false)
        backend.setFindDeviceResultHook { desc in
            guard desc?.deviceID == 100 else { return }
            let shouldGate = gateToken3Discovery.withLock { armed -> Bool in
                guard armed else { return false }
                armed = false
                return true
            }
            if shouldGate {
                token3DiscoveryDone.signal()
                allowToken3AfterDiscovery.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            if token == 3 && state == .running {
                token3Running.signal()
            }
        }
        output.testingOnDeferredWatchInstallCollision = { deviceID, serviceGen in
            if deviceID == 100 && serviceGen == 0 {
                collisionObserved.signal()
            }
        }

        // 1. Start token 1; pause right after backend registered reg=1 for (100, gen=0).
        output.setRunning(true, token: 1)
        XCTAssertEqual(installRegistered.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 1)

        // 2. Complete a stop while reg=1 is still in flight.
        output.stopAndWait(token: 2)
        XCTAssertEqual(output.state, .stopped)

        // 3. Start again on the SAME device 100 and SAME serviceGeneration 0 BEFORE releasing reg=1.
        //    Gate successor after discovery, then deterministically wait for reconciliation to hit
        //    the occupied target reservation (zero sleep dependency).
        gateToken3Discovery.withLock { $0 = true }
        output.setRunning(true, token: 3)
        XCTAssertEqual(output.state, .starting)
        XCTAssertEqual(token3DiscoveryDone.wait(timeout: .now() + 15), .success)
        allowToken3AfterDiscovery.signal()
        XCTAssertEqual(
            collisionObserved.wait(timeout: .now() + 15),
            .success,
            "Token 3 reconciliation must encounter the occupied in-flight reservation for (100, gen=0)"
        )

        XCTAssertTrue(
            backend.duplicateDeviceListenerInstallIDs.isEmpty,
            "Stop followed by start while registration is still in flight must NOT duplicate listener install: \(backend.duplicateDeviceListenerInstallIDs)"
        )
        XCTAssertEqual(
            backend.activeDeviceListenerRegistrationCount,
            1,
            "At most one registration for (100, gen=0) may exist while the prior install is still in flight"
        )

        // 4. Release reg=1: stale registration cleans up, then token 3 installs/watches cleanly and runs.
        allowInstallReturn.signal()
        XCTAssertEqual(token3Running.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 1)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [100])
        XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 100)

        output.stopAndWait(token: 4)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    // MARK: - Phase x Event Matrix Deterministic Coverage

    func testMatrixStoppedPhaseAllEvents() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])

        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let deinitSem = DispatchSemaphore(value: 0)

        do {
            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
            output.onState = { tok, st in
                observations.withLock { $0.append(StateObservation(token: tok, state: st)) }
            }
            output.onDeviceReturned = {
                returnedCount.withLock { $0 += 1 }
            }
            output.testingOnDeinitCompleted = {
                deinitSem.signal()
            }

            // stopped x stop (newer stop token publishes .stopped; stale/duplicate ignored)
            output.stopAndWait(token: 2)
            output.setRunning(false, token: 2)
            output.setRunning(false, token: 1)
            XCTAssertTrue(waitUntil { observations.withLock { $0 == [StateObservation(token: 2, state: .stopped)] } })
            XCTAssertEqual(output.state, .stopped)

            // stopped x token update (newer stop token 3)
            output.stopAndWait(token: 3)
            XCTAssertTrue(waitUntil {
                observations.withLock { $0 == [
                    StateObservation(token: 2, state: .stopped),
                    StateObservation(token: 3, state: .stopped),
                ] }
            })

            // stopped x device lost / alive-only loss / device returned / same-ID restart / rate / buffer / list change:
            // no system or device listeners installed, all backend events are no-ops.
            XCTAssertFalse(backend.hasActiveSystemListeners)
            XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
            backend.setDevices([])
            XCTAssertFalse(backend.emitSystemEvent(.deviceListChanged))
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false)])
            XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100), 0)
            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
            XCTAssertFalse(backend.emitSystemEvent(.deviceListChanged))
            XCTAssertFalse(backend.emitSystemEvent(.audioServiceRestarted))
            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 96_000, bufferFrameSize: 512)])
            XCTAssertEqual(backend.emitDeviceEvent(.sampleRateChanged(200), deviceID: 200), 0)
            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 96_000, bufferFrameSize: 256)])
            XCTAssertEqual(backend.emitDeviceEvent(.bufferFrameSizeChanged(200), deviceID: 200), 0)
            XCTAssertEqual(output.state, .stopped)
            XCTAssertEqual(returnedCount.withLock { $0 }, 0)
            XCTAssertEqual(backend.openUnitCallCount, 0)

            // stopped x stop then start -> starts cleanly under newest token
            output.setRunning(false, token: 4)
            output.setRunning(true, token: 5)
            XCTAssertTrue(waitUntil { output.state == .running && output.metricsSnapshot().boundDeviceID == 200 })
            output.stopAndWait(token: 6)
            XCTAssertEqual(output.state, .stopped)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
        }

        // stopped x deinit
        XCTAssertEqual(deinitSem.wait(timeout: .now() + 15), .success)
        XCTAssertFalse(backend.hasActiveSystemListeners)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
    }

    func testMatrixStartingBufferChangeRebuildsAtNewBufferSize() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])

        let start1Entered = DispatchSemaphore(value: 0)
        let allowStart1 = DispatchSemaphore(value: 0)
        let runningAt256 = DispatchSemaphore(value: 0)

        backend.setStartHook { unit in
            if unit.deviceBufferFrames == 512 {
                start1Entered.signal()
                allowStart1.wait()
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            if token == 1 && state == .running {
                runningAt256.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(start1Entered.wait(timeout: .now() + 15), .success)

        // Buffer frame size changes while worker 1 (512 frames) is blocked in unit.start().
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 256)])
        XCTAssertEqual(backend.emitDeviceEvent(.bufferFrameSizeChanged(100), deviceID: 100), 1)
        XCTAssertTrue(waitUntil { output.testingHasPendingAttempt })

        allowStart1.signal()
        XCTAssertEqual(runningAt256.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })

        XCTAssertEqual(output.metricsSnapshot().deviceBufferFrames, 256)
        XCTAssertEqual(output.timing.ioBufferSeconds, 256.0 / 48_000.0, accuracy: 1e-6)
        XCTAssertEqual(backend.openedUnits.count, 2)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertTrue(backend.openedUnits[1].isStarted)
        XCTAssertEqual(backend.openedUnits[1].deviceBufferFrames, 256)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1, "Watch stays installed across same-device buffer change")

        output.stopAndWait(token: 2)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
    }

    func testMatrixRunningBufferChangeReplacementSameIDRestartAndBenignListChange() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])

        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let returnedSem = DispatchSemaphore(value: 0)
        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { tok, st in
            observations.withLock { $0.append(StateObservation(token: tok, state: st)) }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
            returnedSem.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil {
            output.state == .running && output.testingIsQuiescent && output.metricsSnapshot().deviceBufferFrames == 512
        })
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // 1. running x list change (unchanged device) -> stays running without rebuild.
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })
        XCTAssertEqual(backend.openUnitCallCount, 1)
        XCTAssertEqual(output.state, .running)

        // 2. running x buffer change (unchanged) -> stays running without rebuild.
        XCTAssertEqual(backend.emitDeviceEvent(.bufferFrameSizeChanged(100), deviceID: 100), 1)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // 3. running x buffer change (512 -> 256) -> live rebuild keeping single watch.
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 256)])
        XCTAssertEqual(backend.emitDeviceEvent(.bufferFrameSizeChanged(100), deviceID: 100), 1)
        XCTAssertTrue(waitUntil {
            output.state == .running && output.testingIsQuiescent && output.metricsSnapshot().deviceBufferFrames == 256
        })
        XCTAssertEqual(output.timing.ioBufferSeconds, 256.0 / 48_000.0, accuracy: 1e-6)
        XCTAssertEqual(backend.openUnitCallCount, 2)
        XCTAssertEqual(backend.deviceListenerInstallCount, 1)

        // 4. running x device returned (live replacement device ID 100 -> 200 via list change) -> live rebuild to 200.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000, bufferFrameSize: 256)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertTrue(waitUntil {
            output.state == .running && output.testingIsQuiescent && output.metricsSnapshot().boundDeviceID == 200
        })
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200])
        XCTAssertEqual(backend.openUnitCallCount, 3)

        // 5. running x same-ID restart (200 -> 200 on new daemon generation) -> .deviceMissing then onDeviceReturned + gen-1 watch.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000, bufferFrameSize: 256)])
        backend.emitSystemEvent(.audioServiceRestarted)
        XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(returnedCount.withLock { $0 }, 1)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200])

        // Reopen under token 2 on post-restart 200, then test running x alive-only loss WITH immediate replacement 300.
        output.setRunning(true, token: 2)
        XCTAssertTrue(waitUntil { output.state == .running && output.testingIsQuiescent && output.metricsSnapshot().boundDeviceID == 200 })

        backend.setDevices([makeBlackHoleDescriptor(id: 300, isAlive: true, sampleRate: 48_000, bufferFrameSize: 256)])
        XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(200), deviceID: 200), 1)
        XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil { output.testingIsQuiescent })
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(returnedCount.withLock { $0 }, 2)
        XCTAssertEqual(backend.activeDeviceListenerIDs, [300])

        output.stopAndWait(token: 3)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    func testMatrixDetachingRunningLossPhaseAllEvents() {
        enum DetachEvent: String, CaseIterable {
            case stopThenStart
            case deinitInWillStop
            case deviceLost
            case aliveOnlyLoss
            case aliveOnlyReturnDuringDetach
            case deviceReturned
            case sameIDRestart
            case rateChange
            case bufferChange
            case listChangeUnchangedDead
        }

        for kind in DetachEvent.allCases {
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])

            let runningSem = DispatchSemaphore(value: 0)
            let willStopEntered = DispatchSemaphore(value: 0)
            let allowWillStop = DispatchSemaphore(value: 0)
            let returnedSem = DispatchSemaphore(value: 0)
            let deinitSem = DispatchSemaphore(value: 0)
            let armGate = OSAllocatedUnfairLock<Bool>(initialState: false)
            let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
            let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let detachAcceptedEvents = OSAllocatedUnfairLock<[BackendEvent]>(initialState: [])
            let recordAcceptedEvents = OSAllocatedUnfairLock<Bool>(initialState: false)
            let owner = OSAllocatedUnfairLock<BlackHoleOutput?>(initialState: nil)

            var capturedDeviceHandlers: [@Sendable (BackendEvent) -> Void] = []

            // Keep setup in an inner scope so `owner` is the SOLE remaining reference during `.deinitInWillStop`.
            do {
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
                owner.withLock { $0 = output }
                output.testingOnDeinitCompleted = { deinitSem.signal() }
                output.testingOnBackendEventAccepted = { event, _, accepted in
                    if accepted && recordAcceptedEvents.withLock({ $0 }) {
                        detachAcceptedEvents.withLock { $0.append(event) }
                    }
                }
                output.onState = { tok, st in
                    observations.withLock { $0.append(StateObservation(token: tok, state: st)) }
                    if tok == 1 && st == .running { runningSem.signal() }
                }
                output.onDeviceReturned = {
                    returnedCount.withLock { $0 += 1 }
                    returnedSem.signal()
                }
                output.onStreamEvent = { event in
                    guard case .willStop = event else { return }
                    let shouldGate = armGate.withLock { a -> Bool in
                        guard a else { return false }
                        a = false
                        return true
                    }
                    if shouldGate {
                        if kind == .deinitInWillStop {
                            let dropped = owner.withLock { cur -> BlackHoleOutput? in
                                let existing = cur
                                cur = nil
                                return existing
                            }
                            _ = dropped
                            return
                        }
                        willStopEntered.signal()
                        allowWillStop.wait()
                    }
                }

                output.setRunning(true, token: 1)
                XCTAssertEqual(runningSem.wait(timeout: .now() + 15), .success, "kind=\(kind.rawValue)")
                XCTAssertTrue(waitUntil { output.testingIsQuiescent }, "kind=\(kind.rawValue)")
                capturedDeviceHandlers = backend.snapshotDeviceHandlers(deviceID: 100)
                XCTAssertEqual(capturedDeviceHandlers.count, 1, "kind=\(kind.rawValue)")
            }

            // Trigger running-loss detach into `.detachingRunningLoss` and pause inside `.willStop`.
            armGate.withLock { $0 = true }
            if kind == .aliveOnlyReturnDuringDetach {
                backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false, sampleRate: 48_000, bufferFrameSize: 512)])
                XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100), 1, "kind=\(kind.rawValue)")
            } else {
                backend.setDevices([])
                XCTAssertTrue(backend.emitSystemEvent(.deviceListChanged), "kind=\(kind.rawValue)")
            }

            if kind != .deinitInWillStop {
                XCTAssertEqual(willStopEntered.wait(timeout: .now() + 15), .success, "kind=\(kind.rawValue)")
                guard let output = owner.withLock({ $0 }) else {
                    XCTFail("Missing owner for kind=\(kind.rawValue)")
                    return
                }

                detachAcceptedEvents.withLock { $0.removeAll() }
                recordAcceptedEvents.withLock { $0 = true }

                switch kind {
                case .stopThenStart:
                    backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
                    output.setRunning(false, token: 2)
                    output.setRunning(true, token: 3)
                case .deviceLost, .listChangeUnchangedDead:
                    backend.setDevices([])
                    XCTAssertTrue(backend.emitSystemEvent(.deviceListChanged), "kind=\(kind.rawValue)")
                    XCTAssertEqual(detachAcceptedEvents.withLock { $0 }, [.deviceListChanged], "kind=\(kind.rawValue)")
                case .aliveOnlyLoss:
                    // Deliver captured pre-removal handler during detach; forwarding gate must suppress it.
                    for handler in capturedDeviceHandlers {
                        handler(.deviceIsAliveChanged(100))
                    }
                    XCTAssertEqual(capturedDeviceHandlers.count, 1, "kind=\(kind.rawValue)")
                    XCTAssertTrue(detachAcceptedEvents.withLock { $0.isEmpty }, "Pre-removal alive handler must be rejected during detach")
                case .aliveOnlyReturnDuringDetach:
                    // Retained liveness watch on enumerated dead device 100 must receive and accept false -> true during detach.
                    backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
                    XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100), 1, "kind=\(kind.rawValue)")
                    XCTAssertEqual(detachAcceptedEvents.withLock { $0 }, [.deviceIsAliveChanged(100)], "kind=\(kind.rawValue)")
                case .deviceReturned:
                    backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
                    XCTAssertTrue(backend.emitSystemEvent(.deviceListChanged), "kind=\(kind.rawValue)")
                    XCTAssertEqual(detachAcceptedEvents.withLock { $0 }, [.deviceListChanged], "kind=\(kind.rawValue)")
                case .sameIDRestart:
                    backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
                    XCTAssertTrue(backend.emitSystemEvent(.audioServiceRestarted), "kind=\(kind.rawValue)")
                    XCTAssertEqual(detachAcceptedEvents.withLock { $0 }, [.audioServiceRestarted], "kind=\(kind.rawValue)")
                case .rateChange:
                    for handler in capturedDeviceHandlers {
                        handler(.sampleRateChanged(100))
                    }
                    XCTAssertEqual(capturedDeviceHandlers.count, 1, "kind=\(kind.rawValue)")
                    XCTAssertTrue(detachAcceptedEvents.withLock { $0.isEmpty }, "Pre-removal rate handler must be rejected during detach")
                case .bufferChange:
                    for handler in capturedDeviceHandlers {
                        handler(.bufferFrameSizeChanged(100))
                    }
                    XCTAssertEqual(capturedDeviceHandlers.count, 1, "kind=\(kind.rawValue)")
                    XCTAssertTrue(detachAcceptedEvents.withLock { $0.isEmpty }, "Pre-removal buffer handler must be rejected during detach")
                case .deinitInWillStop:
                    break
                }

                recordAcceptedEvents.withLock { $0 = false }
                allowWillStop.signal()
                XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent }, "kind=\(kind.rawValue)")

                switch kind {
                case .stopThenStart:
                    XCTAssertEqual(output.state, .running, "kind=\(kind.rawValue)")
                    XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 200, "kind=\(kind.rawValue)")
                    XCTAssertEqual(
                        observations.withLock { $0 },
                        [
                            StateObservation(token: 1, state: .starting),
                            StateObservation(token: 1, state: .running),
                            StateObservation(token: 2, state: .stopped),
                            StateObservation(token: 3, state: .starting),
                            StateObservation(token: 3, state: .running),
                        ],
                        "kind=\(kind.rawValue)"
                    )
                case .deviceReturned:
                    XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success, "kind=\(kind.rawValue)")
                    XCTAssertEqual(output.state, .deviceMissing, "kind=\(kind.rawValue)")
                    XCTAssertEqual(returnedCount.withLock { $0 }, 1, "kind=\(kind.rawValue)")
                    XCTAssertEqual(backend.activeDeviceListenerIDs, [200], "kind=\(kind.rawValue)")
                case .sameIDRestart, .aliveOnlyReturnDuringDetach:
                    XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success, "kind=\(kind.rawValue)")
                    XCTAssertEqual(output.state, .deviceMissing, "kind=\(kind.rawValue)")
                    XCTAssertEqual(returnedCount.withLock { $0 }, 1, "kind=\(kind.rawValue)")
                    XCTAssertEqual(backend.activeDeviceListenerIDs, [100], "kind=\(kind.rawValue)")
                case .deviceLost, .aliveOnlyLoss, .rateChange, .bufferChange, .listChangeUnchangedDead:
                    XCTAssertEqual(output.state, .deviceMissing, "kind=\(kind.rawValue)")
                    XCTAssertEqual(returnedCount.withLock { $0 }, 0, "kind=\(kind.rawValue)")
                    XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty, "kind=\(kind.rawValue)")
                case .deinitInWillStop:
                    break
                }

                output.stopAndWait(token: 10)
                owner.withLock { $0 = nil }
            }

            // Runs for ALL cases including `.deinitInWillStop` (never bypassed).
            XCTAssertEqual(deinitSem.wait(timeout: .now() + 15), .success, "kind=\(kind.rawValue)")
            XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0, "kind=\(kind.rawValue)")
            XCTAssertFalse(backend.hasActiveSystemListeners, "kind=\(kind.rawValue)")
            XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount, "kind=\(kind.rawValue)")
        }
    }

    func testMatrixDeviceMissingPhaseAllEvents() {
        let backend = FakeOutputBackend()
        backend.setDevices([])

        let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let returnedSem = DispatchSemaphore(value: 0)
        let deinitSem = DispatchSemaphore(value: 0)

        do {
            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
            output.testingOnDeinitCompleted = { deinitSem.signal() }
            output.onState = { tok, st in
                observations.withLock { $0.append(StateObservation(token: tok, state: st)) }
            }
            output.onDeviceReturned = {
                returnedCount.withLock { $0 += 1 }
                returnedSem.signal()
            }

            // Enter .deviceMissing with no device present.
            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil { output.state == .deviceMissing && output.testingIsQuiescent })

            // 1. deviceMissing x list change (still absent) -> stays .deviceMissing, 0 returns.
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 0)

            // 2. deviceMissing x start/token update while still absent -> (2, .starting), (2, .deviceMissing).
            output.setRunning(true, token: 2)
            XCTAssertTrue(waitUntil {
                observations.withLock { $0.suffix(2) == [
                    StateObservation(token: 2, state: .starting),
                    StateObservation(token: 2, state: .deviceMissing),
                ] } && output.testingIsQuiescent
            })

            // 3. deviceMissing x device returned (200) -> watches 200 and emits onDeviceReturned once.
            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 1)
            XCTAssertEqual(backend.activeDeviceListenerIDs, [200])

            // 4. deviceMissing x list change (same live 200 already reported) -> stays watched, no duplicate return.
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 1)
            XCTAssertEqual(backend.activeDeviceListenerIDs, [200])

            // 5. deviceMissing x rate change on watched 200 -> stays watched, no duplicate return, no auto-open.
            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 96_000, bufferFrameSize: 512)])
            XCTAssertEqual(backend.emitDeviceEvent(.sampleRateChanged(200), deviceID: 200), 1)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(output.state, .deviceMissing)
            XCTAssertEqual(returnedCount.withLock { $0 }, 1)
            XCTAssertEqual(backend.openUnitCallCount, 0)

            // 6. deviceMissing x buffer change on watched 200 -> stays watched, no duplicate return, no auto-open.
            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 96_000, bufferFrameSize: 256)])
            XCTAssertEqual(backend.emitDeviceEvent(.bufferFrameSizeChanged(200), deviceID: 200), 1)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(output.state, .deviceMissing)
            XCTAssertEqual(returnedCount.withLock { $0 }, 1)
            XCTAssertEqual(backend.openUnitCallCount, 0)

            // 7. deviceMissing x list change (replaced 200 -> 300) -> moves watch to 300 and emits onDeviceReturned.
            backend.setDevices([makeBlackHoleDescriptor(id: 300, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 2)
            XCTAssertEqual(backend.activeDeviceListenerIDs, [300])

            // 8. deviceMissing x device lost (300 disappears via list change) -> clears watch & reported state.
            backend.setDevices([])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
            XCTAssertEqual(output.state, .deviceMissing)

            // 9. deviceMissing x stop then start -> cleans up and starts fresh on live 400.
            backend.setDevices([makeBlackHoleDescriptor(id: 400, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
            output.setRunning(false, token: 3)
            output.setRunning(true, token: 4)
            XCTAssertTrue(waitUntil { output.state == .running && output.testingIsQuiescent && output.metricsSnapshot().boundDeviceID == 400 })

            // Re-enter .deviceMissing with a watched returned device, then test deviceMissing x deinit.
            backend.setDevices([])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil { output.state == .deviceMissing && output.testingIsQuiescent })
            backend.setDevices([makeBlackHoleDescriptor(id: 500, isAlive: true)])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
            XCTAssertEqual(backend.activeDeviceListenerIDs, [500])
        }

        // 10. deviceMissing x deinit (while watching returned 500) -> removes watch & system listeners cleanly.
        XCTAssertEqual(deinitSem.wait(timeout: .now() + 15), .success)
        XCTAssertFalse(backend.hasActiveSystemListeners)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
    }

    func testMatrixFailedPhaseAllEvents() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
        backend.setStartError(OutputBackendError.startFailed(-10851))

        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let returnedSem = DispatchSemaphore(value: 0)
        let deinitSem = DispatchSemaphore(value: 0)

        do {
            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
            output.testingOnDeinitCompleted = { deinitSem.signal() }
            output.onDeviceReturned = {
                returnedCount.withLock { $0 += 1 }
                returnedSem.signal()
            }

            // Enter .failed on live device 100.
            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil {
                if case .failed = output.state { return output.testingIsQuiescent }
                return false
            })
            XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
            XCTAssertEqual(returnedCount.withLock { $0 }, 0)

            // 1. failed x list change (same failed device 100 unchanged) -> stays .failed, no spurious return.
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 0)

            // 2. failed x same-ID restart (100 on new service generation) -> clears failedDescriptor, watches 100, fires return!
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
            backend.emitSystemEvent(.audioServiceRestarted)
            XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 1)
            XCTAssertEqual(backend.activeDeviceListenerIDs, [100])

            // 3. failed x rate change on watched returned device -> stays watched, no duplicate return.
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 96_000, bufferFrameSize: 512)])
            XCTAssertEqual(backend.emitDeviceEvent(.sampleRateChanged(100), deviceID: 100), 1)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 1)

            // 4. failed x buffer change on watched returned device -> stays watched, no duplicate return.
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 96_000, bufferFrameSize: 256)])
            XCTAssertEqual(backend.emitDeviceEvent(.bufferFrameSizeChanged(100), deviceID: 100), 1)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 1)

            // 5. failed x alive-only loss on watched returned device -> clears reported state, retains liveness watch, stays .failed.
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false, sampleRate: 96_000, bufferFrameSize: 256)])
            XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100), 1)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(backend.activeDeviceListenerIDs, [100])

            // 6. failed x device returned (new live device 200) -> watches 200, publishes onDeviceReturned.
            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 2)
            XCTAssertEqual(backend.activeDeviceListenerIDs, [200])

            // 7. failed x device lost (200 disappears via list change) -> clears watch & reported state.
            backend.setDevices([])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil { output.testingIsQuiescent })
            XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)

            // 8. failed x stop then start (after clearing error) -> starts cleanly and reaches .running on 300.
            backend.setStartError(nil)
            backend.setDevices([makeBlackHoleDescriptor(id: 300, isAlive: true, sampleRate: 48_000, bufferFrameSize: 512)])
            output.setRunning(false, token: 2)
            output.setRunning(true, token: 3)
            XCTAssertTrue(waitUntil { output.state == .running && output.testingIsQuiescent && output.metricsSnapshot().boundDeviceID == 300 })

            // Re-enter .failed, then test failed x deinit.
            backend.setStartError(OutputBackendError.startFailed(-10851))
            output.stopAndWait(token: 4)
            output.setRunning(true, token: 5)
            XCTAssertTrue(waitUntil {
                if case .failed = output.state { return output.testingIsQuiescent }
                return false
            })
        }

        // 9. failed x deinit -> cleans up all listeners and completes promptly.
        XCTAssertEqual(deinitSem.wait(timeout: .now() + 15), .success)
        XCTAssertFalse(backend.hasActiveSystemListeners)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
    }

    // MARK: - s4i-review –4 & 7 Regressions

    func testRestartStopStartReinstallsSystemListenersAndHandlesSecondRestart() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])
        backend.setInvalidateSystemListenersOnServiceRestart(true)

        let willStartEntered = DispatchSemaphore(value: 0)
        let allowWillStart = DispatchSemaphore(value: 0)
        let token3Running = DispatchSemaphore(value: 0)
        let token3Missing = DispatchSemaphore(value: 0)
        let gateArmed = OSAllocatedUnfairLock<Bool>(initialState: true)

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onStreamEvent = { event in
            if case .willStart(_, onDevice: true) = event {
                let shouldGate = gateArmed.withLock { armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }
                if shouldGate {
                    willStartEntered.signal()
                    allowWillStart.wait()
                }
            }
        }
        output.onState = { token, state in
            if token == 3 && state == .running {
                token3Running.signal()
            } else if token == 3 && state == .deviceMissing {
                token3Missing.signal()
            }
        }

        // Start token 1 and pause controlQueue inside `.willStart(onDevice: true)`.
        output.setRunning(true, token: 1)
        XCTAssertEqual(willStartEntered.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(backend.systemListenerInstallCount, 1)

        // Queue restart -> stop(2) -> start(3) BEFORE controlQueue drains them.
        // Fake backend invalidates old system registrations on audioServiceRestarted.
        XCTAssertTrue(backend.emitSystemEvent(.audioServiceRestarted))
        XCTAssertFalse(backend.hasActiveSystemListeners)
        output.setRunning(false, token: 2)
        output.setRunning(true, token: 3)

        allowWillStart.signal()
        XCTAssertEqual(token3Running.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        XCTAssertTrue(
            backend.hasActiveSystemListeners,
            "System listeners must be reinstalled for the new service generation before opening token 3"
        )
        XCTAssertEqual(backend.systemListenerInstallCount, 2)

        // Second daemon restart must be received and transition token 3 out of .running.
        backend.setDevices([])
        XCTAssertTrue(
            backend.emitSystemEvent(.audioServiceRestarted),
            "Second daemon restart must have a live system listener registration"
        )
        XCTAssertEqual(token3Missing.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(output.state, .deviceMissing)
        XCTAssertEqual(backend.systemListenerInstallCount, 3)

        output.stopAndWait(token: 4)
        XCTAssertFalse(backend.hasActiveSystemListeners)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
    }

    func testAliveOnlyReturnOnSameIDWithoutListChangeOrRestartPublishesDeviceReturned() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let running1 = DispatchSemaphore(value: 0)
        let missing1 = DispatchSemaphore(value: 0)
        let running2 = DispatchSemaphore(value: 0)
        let missing2 = DispatchSemaphore(value: 0)
        let returnedSem = DispatchSemaphore(value: 0)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            if token == 1 && state == .running {
                running1.signal()
            } else if token == 1 && state == .deviceMissing {
                missing1.signal()
            } else if token == 2 && state == .running {
                running2.signal()
            } else if token == 2 && state == .deviceMissing {
                missing2.signal()
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
            returnedSem.signal()
        }

        // Subcase A: Running device 100 becomes dead while staying enumerated.
        output.setRunning(true, token: 1)
        XCTAssertEqual(running1.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: false, sampleRate: 48_000)])
        XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100), 1)
        XCTAssertEqual(missing1.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        XCTAssertEqual(
            backend.activeDeviceListenerIDs,
            [100],
            "Enumerated but dead matching device must retain a liveness watch"
        )
        XCTAssertEqual(returnedCount.withLock { $0 }, 0)
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // Device 100 returns alive (false -> true) with ONLY DeviceIsAlive changing (no list change / restart).
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])
        XCTAssertEqual(
            backend.emitDeviceEvent(.deviceIsAliveChanged(100), deviceID: 100),
            1,
            "Retained liveness watch must receive alive-only false -> true transition"
        )
        XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 1)
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // Reopen on recovered 100, then remove 100 completely from device list -> watch MUST be removed.
        output.setRunning(true, token: 2)
        XCTAssertEqual(running2.wait(timeout: .now() + 15), .success)
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(missing2.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty, "Actual disappearance must remove the watch")

        // Subcase B: Returning candidate 200 dies during validation while staying enumerated,
        // then becomes alive again via DeviceIsAlive alone.
        let kill200Once = OSAllocatedUnfairLock<Bool>(initialState: true)
        backend.setDeviceListenerHook { deviceID, _ in
            guard deviceID == 200 else { return }
            let first = kill200Once.withLock { armed -> Bool in
                guard armed else { return false }
                armed = false
                return true
            }
            if first {
                backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: false, sampleRate: 48_000)])
            }
        }

        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent && backend.activeDeviceListenerIDs == [200] })
        XCTAssertEqual(returnedCount.withLock { $0 }, 1, "Dead candidate 200 must not fire onDeviceReturned")

        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        XCTAssertEqual(backend.emitDeviceEvent(.deviceIsAliveChanged(200), deviceID: 200), 1)
        XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 2)

        output.stopAndWait(token: 3)
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
        XCTAssertTrue(backend.duplicateDeviceListenerInstallIDs.isEmpty)
        XCTAssertTrue(backend.duplicateDeviceListenerRemovalHandles.isEmpty)
    }

    func testQueuedRestartBeforeDetachedMissingLockIsProcessedBeforePublishingMissing() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let running1 = DispatchSemaphore(value: 0)
        let beforeLockEntered = DispatchSemaphore(value: 0)
        let allowPublishLock = DispatchSemaphore(value: 0)
        let missing1 = DispatchSemaphore(value: 0)
        let returnedSem = DispatchSemaphore(value: 0)

        let gateArmed = OSAllocatedUnfairLock<Bool>(initialState: false)
        let missingPublishedNs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let systemReinstalledNs = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let systemInstallSeq = OSAllocatedUnfairLock<Int>(initialState: 0)

        backend.setAtomicSystemListenerInstalledObserver { nowNs in
            let n = systemInstallSeq.withLock { c -> Int in
                c += 1
                return c
            }
            if n >= 2 {
                systemReinstalledNs.withLock { $0 = nowNs }
            }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.testingBeforeTerminalPublishLockHook = {
            let shouldGate = gateArmed.withLock { armed -> Bool in
                guard armed else { return false }
                armed = false
                return true
            }
            if shouldGate {
                beforeLockEntered.signal()
                allowPublishLock.wait()
            }
        }
        output.testingOnPublishedNotification = { notification in
            if case .state(1, .deviceMissing, let pubNs, _) = notification {
                missingPublishedNs.withLock { $0 = pubNs }
            }
        }
        output.onState = { token, state in
            if token == 1 && state == .running {
                running1.signal()
            } else if token == 1 && state == .deviceMissing {
                missing1.signal()
            }
        }
        output.onDeviceReturned = {
            returnedSem.signal()
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(running1.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(backend.systemListenerInstallCount, 1)

        // Detach running unit due to loss and pause immediately before acquiring terminal-publication lock.
        gateArmed.withLock { $0 = true }
        backend.setDevices([])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(beforeLockEntered.wait(timeout: .now() + 15), .success)

        // Queue a daemon restart with replacement device 200 BEFORE terminal publication acquires the lock.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.audioServiceRestarted)
        allowPublishLock.signal()

        XCTAssertEqual(missing1.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(returnedSem.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })

        XCTAssertEqual(backend.systemListenerInstallCount, 2)
        let pubNs = missingPublishedNs.withLock { $0 }
        let reinstNs = systemReinstalledNs.withLock { $0 }
        XCTAssertNotNil(pubNs)
        XCTAssertNotNil(reinstNs)
        if let pubNs, let reinstNs {
            XCTAssertGreaterThanOrEqual(
                pubNs,
                reinstNs,
                ".deviceMissing must not overtake an already-accepted daemon restart"
            )
        }
        XCTAssertEqual(backend.activeDeviceListenerIDs, [200])

        output.stopAndWait(token: 2)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
    }

    func testPersistentPostStartBindingReadbackFailurePublishesFailedWithoutRetryLoop() {
        let backend = FakeOutputBackend()
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])
        backend.setPostStartReadBackOverride(999)

        let nextTokenBox = OSAllocatedUnfairLock<UInt64>(initialState: 1)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let token1Failed = DispatchSemaphore(value: 0)
        let token2Failed = DispatchSemaphore(value: 0)
        let recoveredRunning = DispatchSemaphore(value: 0)

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        output.onState = { token, state in
            if token == 1, case .failed = state {
                token1Failed.signal()
            } else if token == 2, case .failed = state {
                token2Failed.signal()
            } else if state == .running {
                recoveredRunning.signal()
            }
        }
        // Receiver-style automatic reopening on onDeviceReturned (bounded so a failing pre-fix loop exits cleanly).
        output.onDeviceReturned = {
            let count = returnedCount.withLock { c -> Int in
                c += 1
                return c
            }
            guard count <= 8 else { return }
            let nextTok = nextTokenBox.withLock { t -> UInt64 in
                t += 1
                return t
            }
            output.setRunning(true, token: nextTok)
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(
            token1Failed.wait(timeout: .now() + 15),
            .success,
            "Post-start binding readback failure on an unchanged healthy device must publish .failed, not .deviceMissing"
        )
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 0, "Failed descriptor must not immediately fire onDeviceReturned")
        XCTAssertEqual(backend.openUnitCallCount, 1, "Must not enter an immediate retry loop")

        // Unrelated device-list churn with the same unchanged device must not trigger an immediate return.
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 0)
        XCTAssertEqual(backend.openUnitCallCount, 1)

        // Receiver normal backoff retry (token 2) while readback still fails -> fails once again, still no loop.
        nextTokenBox.withLock { $0 = 2 }
        output.setRunning(true, token: 2)
        XCTAssertEqual(token2Failed.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 0)
        XCTAssertEqual(backend.openUnitCallCount, 2)

        // Genuine replacement device 200 appears healthy -> immediate return fires ONCE and receiver reopens to .running!
        backend.setPostStartReadBackOverride(nil)
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertEqual(recoveredRunning.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 1)
        XCTAssertEqual(output.metricsSnapshot().boundDeviceID, 200)

        output.stopAndWait(token: 100)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
        XCTAssertEqual(backend.deviceListenerInstallCount, backend.deviceListenerRemoveCount)
    }

    func testQueuedReturnDroppedOnStopNewTokenOrServiceRestart() {
        // Subcase A: Queued return behind a blocked state handler is invalidated at stopAndWait while
        // preserving ordered state notifications.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([])

            let missingHandlerEntered = DispatchSemaphore(value: 0)
            let allowMissingHandler = DispatchSemaphore(value: 0)
            let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
            let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
            output.onState = { token, state in
                observations.withLock { $0.append(StateObservation(token: token, state: state)) }
                if token == 1 && state == .deviceMissing {
                    missingHandlerEntered.signal()
                    allowMissingHandler.wait()
                }
            }
            output.onDeviceReturned = {
                returnedCount.withLock { $0 += 1 }
            }

            output.setRunning(true, token: 1)
            XCTAssertEqual(missingHandlerEntered.wait(timeout: .now() + 15), .success)

            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingPendingReturnNotificationCount == 1 })

            output.stopAndWait(token: 2)
            XCTAssertEqual(output.testingPendingReturnNotificationCount, 0, "stop acceptance must invalidate queued returns")

            allowMissingHandler.signal()
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 0, "Stopped output must never deliver stale queued return")
            XCTAssertEqual(
                observations.withLock { $0 },
                [
                    StateObservation(token: 1, state: .starting),
                    StateObservation(token: 1, state: .deviceMissing),
                    StateObservation(token: 2, state: .stopped),
                ]
            )
        }

        // Subcase B: Queued return belonging to an older token is discarded after a newer start token is accepted.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([])

            let missingHandlerEntered = DispatchSemaphore(value: 0)
            let allowMissingHandler = DispatchSemaphore(value: 0)
            let observations = OSAllocatedUnfairLock<[StateObservation]>(initialState: [])
            let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
            output.onState = { token, state in
                observations.withLock { $0.append(StateObservation(token: token, state: state)) }
                if token == 1 && state == .deviceMissing {
                    missingHandlerEntered.signal()
                    allowMissingHandler.wait()
                }
            }
            output.onDeviceReturned = {
                returnedCount.withLock { $0 += 1 }
            }

            output.setRunning(true, token: 1)
            XCTAssertEqual(missingHandlerEntered.wait(timeout: .now() + 15), .success)

            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingPendingReturnNotificationCount == 1 })

            output.setRunning(true, token: 2)
            allowMissingHandler.signal()
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.state == .running && output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 0, "Older-token queued return must be dropped")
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

        // Subcase C: Queued return belonging to an older service generation is discarded after audioServiceRestarted.
        do {
            let backend = FakeOutputBackend()
            backend.setDevices([])

            let missingHandlerEntered = DispatchSemaphore(value: 0)
            let allowMissingHandler = DispatchSemaphore(value: 0)
            let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
            output.onState = { token, state in
                if token == 1 && state == .deviceMissing {
                    missingHandlerEntered.signal()
                    allowMissingHandler.wait()
                }
            }
            output.onDeviceReturned = {
                returnedCount.withLock { $0 += 1 }
            }

            output.setRunning(true, token: 1)
            XCTAssertEqual(missingHandlerEntered.wait(timeout: .now() + 15), .success)

            backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingPendingReturnNotificationCount == 1 })

            backend.setDevices([])
            backend.emitSystemEvent(.audioServiceRestarted)
            XCTAssertTrue(waitUntil(timeout: 15.0) { backend.systemListenerInstallCount == 2 })

            allowMissingHandler.signal()
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
            XCTAssertEqual(returnedCount.withLock { $0 }, 0, "Older-generation queued return must be dropped")
            output.stopAndWait(token: 2)
        }
    }

    func testAudioServiceRestartAcceptedInvalidatesQueuedReturnWhileControlQueueBlocked() {
        let backend = FakeOutputBackend()
        backend.setDevices([])

        let missingHandlerEntered = DispatchSemaphore(value: 0)
        let allowMissingHandler = DispatchSemaphore(value: 0)
        let controlQueueBlocked = DispatchSemaphore(value: 0)
        let allowControlQueue = DispatchSemaphore(value: 0)
        let replacePullDone = DispatchSemaphore(value: 0)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let blockNextWillStart = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseState = OSAllocatedUnfairLock<(missingReleased: Bool, controlReleased: Bool)>(
            initialState: (false, false)
        )
        var replacePullStarted = false

        func releaseMissingHandlerOnce() {
            let shouldSignal = releaseState.withLock { st -> Bool in
                guard !st.missingReleased else { return false }
                st.missingReleased = true
                return true
            }
            if shouldSignal { allowMissingHandler.signal() }
        }

        func releaseControlQueueOnce() {
            let shouldSignal = releaseState.withLock { st -> Bool in
                guard !st.controlReleased else { return false }
                st.controlReleased = true
                return true
            }
            if shouldSignal { allowControlQueue.signal() }
        }

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        defer {
            releaseMissingHandlerOnce()
            releaseControlQueueOnce()
            if replacePullStarted {
                _ = replacePullDone.wait(timeout: .now() + 5)
            }
            output.replacePull(nil)
            output.stopAndWait(token: 2)
        }

        output.onState = { token, state in
            if token == 1 && state == .deviceMissing {
                missingHandlerEntered.signal()
                allowMissingHandler.wait()
            }
        }
        output.onStreamEvent = { event in
            if case .willStart = event {
                let shouldBlock = blockNextWillStart.withLock { armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }
                if shouldBlock {
                    controlQueueBlocked.signal()
                    allowControlQueue.wait()
                }
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
        }

        // 1. Reach .deviceMissing and hold callbackQueue inside onState(1, .deviceMissing).
        output.setRunning(true, token: 1)
        XCTAssertEqual(missingHandlerEntered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(backend.systemListenerInstallCount, 1)

        // 2. Device 200 appears -> enqueue a pending .deviceReturned behind the blocked state handler.
        backend.setDevices([makeBlackHoleDescriptor(id: 200, isAlive: true, sampleRate: 48_000)])
        backend.emitSystemEvent(.deviceListChanged)
        XCTAssertTrue(waitUntil(timeout: 5.0) { output.testingPendingReturnNotificationCount == 1 })

        // 3. Block controlQueue inside replacePull's drain-timer .willStart so the upcoming
        //    .audioServiceRestarted can be accepted under machineLock without being processed yet.
        blockNextWillStart.withLock { $0 = true }
        replacePullStarted = true
        DispatchQueue.global().async {
            output.replacePull { _, _, _ in }
            replacePullDone.signal()
        }
        XCTAssertEqual(controlQueueBlocked.wait(timeout: .now() + 5), .success)

        // 4. Accept .audioServiceRestarted while controlQueue is blocked.
        let restartAccepted = OSAllocatedUnfairLock<Bool>(initialState: false)
        output.testingOnBackendEventAccepted = { event, _, accepted in
            if event == .audioServiceRestarted && accepted {
                restartAccepted.withLock { $0 = true }
            }
        }
        backend.setDevices([])
        XCTAssertTrue(backend.emitSystemEvent(.audioServiceRestarted))
        XCTAssertTrue(restartAccepted.withLock { $0 }, "audioServiceRestarted must be accepted under machineLock")
        XCTAssertEqual(
            backend.systemListenerInstallCount,
            1,
            "controlQueue must still be blocked before processing audioServiceRestarted"
        )
        XCTAssertEqual(
            output.testingPendingReturnNotificationCount,
            0,
            "Accepting audioServiceRestarted must invalidate pending return notifications immediately under machineLock"
        )

        // 5. Release callbackQueue while controlQueue is STILL blocked: old return must NOT be delivered.
        releaseMissingHandlerOnce()
        XCTAssertTrue(
            waitUntil(timeout: 5.0) { !output.testingIsDrainingNotifications },
            "callbackQueue must finish draining while controlQueue remains blocked"
        )
        XCTAssertEqual(
            backend.systemListenerInstallCount,
            1,
            "controlQueue must still be blocked throughout notification delivery"
        )
        XCTAssertEqual(
            returnedCount.withLock { $0 },
            0,
            "Old queued return must not be delivered after audioServiceRestarted acceptance while controlQueue is blocked"
        )

        // 6. Unblock controlQueue and verify restart finishes cleanly with zero old returns.
        releaseControlQueueOnce()
        XCTAssertEqual(replacePullDone.wait(timeout: .now() + 5), .success)
        replacePullStarted = false
        XCTAssertTrue(waitUntil(timeout: 5.0) { backend.systemListenerInstallCount == 2 && output.testingIsQuiescent })
        XCTAssertEqual(returnedCount.withLock { $0 }, 0)
    }

    // MARK: - Render Callback Watchdog Tests

    func testWatchdogPublishesFailedOnceWhenRenderCounterStandsStill() {
        XCTAssertEqual(BlackHoleOutput.watchdogIntervalNs, 1_000_000_000)
        XCTAssertEqual(BlackHoleOutput.watchdogStallThresholdNs, 2_000_000_000)

        let fakeUptimeNs = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000)
        let clockReads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(false)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let runningSem = DispatchSemaphore(value: 0)
        let failedSem = DispatchSemaphore(value: 0)
        let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let returnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let streamBalance = OSAllocatedUnfairLock<(active: Bool, violation: String?)>(initialState: (false, nil))

        // Drive production 2 s stall threshold via injected uptime clock so slow scheduling cannot race it.
        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogIntervalNs: 50_000_000,
            watchdogStallThresholdNs: BlackHoleOutput.watchdogStallThresholdNs,
            watchdogNowNs: {
                clockReads.withLock { $0 += 1 }
                return fakeUptimeNs.withLock { $0 }
            }
        )
        output.onState = { token, state in
            if token == 1 && state == .running {
                runningSem.signal()
            } else if token == 1, case .failed = state {
                failedCount.withLock { $0 += 1 }
                failedSem.signal()
            }
        }
        output.onDeviceReturned = {
            returnedCount.withLock { $0 += 1 }
        }
        output.onStreamEvent = { event in
            streamBalance.withLock { st in
                switch event {
                case .willStart:
                    if st.active { st.violation = "double willStart" }
                    st.active = true
                case .willStop:
                    if !st.active { st.violation = "unmatched willStop" }
                    st.active = false
                }
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertEqual(runningSem.wait(timeout: .now() + 15), .success)

        // Must NOT fire prematurely before 2 seconds (advance 1.9 s and observe >= 2 watchdog ticks).
        fakeUptimeNs.withLock { $0 += 1_900_000_000 }
        let readsBeforePreCheck = clockReads.withLock { $0 }
        XCTAssertTrue(waitUntil(timeout: 15.0) { clockReads.withLock { $0 >= readsBeforePreCheck + 2 } })
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(failedCount.withLock { $0 }, 0)

        // Must publish .failed once after 2 seconds of zero render progress.
        fakeUptimeNs.withLock { $0 += 200_000_000 }
        XCTAssertEqual(failedSem.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        if case .failed = output.state {} else {
            XCTFail("Expected .failed after render stall, got \(output.state)")
        }
        XCTAssertEqual(failedCount.withLock { $0 }, 1)
        XCTAssertEqual(returnedCount.withLock { $0 }, 0, "Watchdog failure must let receiver use normal backoff without immediate return")
        XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
        XCTAssertFalse(backend.openedUnits[0].isStarted)
        XCTAssertFalse(streamBalance.withLock { $0.active })
        XCTAssertNil(streamBalance.withLock { $0.violation })

        // Verify .failed is NOT published a second time on subsequent intervals.
        fakeUptimeNs.withLock { $0 += 3_000_000_000 }
        usleep(120_000)
        XCTAssertEqual(failedCount.withLock { $0 }, 1)

        // Receiver normal backoff reopen with live callbacks recovers cleanly.
        backend.setDriveRenderCallbacks(true)
        output.setRunning(true, token: 2)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.state == .running && output.testingIsQuiescent })
        output.stopAndWait(token: 3)
        XCTAssertEqual(backend.activeDeviceListenerRegistrationCount, 0)
    }

    func testWatchdogDoesNotFireWhileRenderCounterMoves() {
        let fakeUptimeNs = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000)
        let clockReads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let failedSem = DispatchSemaphore(value: 0)
        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogIntervalNs: 50_000_000,
            watchdogStallThresholdNs: 200_000_000,
            watchdogNowNs: {
                clockReads.withLock { $0 += 1 }
                return fakeUptimeNs.withLock { $0 }
            }
        )
        output.onState = { _, state in
            if case .failed = state {
                failedCount.withLock { $0 += 1 }
                failedSem.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.state == .running })

        // Advance > 3x stall threshold across 5 steps, waiting for real render callbacks and a watchdog tick
        // at each step so thread pauses cannot manufacture a false stall or short callback count.
        for _ in 0..<5 {
            let cbBefore = mic_output_rt_callback_count(output.testingRTState)
            XCTAssertTrue(waitUntil(timeout: 15.0) { mic_output_rt_callback_count(output.testingRTState) >= cbBefore + 2 })
            fakeUptimeNs.withLock { $0 += 150_000_000 }
            let readsBefore = clockReads.withLock { $0 }
            XCTAssertTrue(waitUntil(timeout: 15.0) { clockReads.withLock { $0 >= readsBefore + 1 } })
        }
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(failedCount.withLock { $0 }, 0)
        XCTAssertGreaterThanOrEqual(mic_output_rt_callback_count(output.testingRTState), 10)

        // Once callbacks actually stop and uptime advances past threshold, watchdog trips once.
        backend.openedUnits[0].stopRenderCallbacks()
        let readsAtStop = clockReads.withLock { $0 }
        XCTAssertTrue(waitUntil(timeout: 15.0) { clockReads.withLock { $0 >= readsAtStop + 1 } })
        fakeUptimeNs.withLock { $0 += 250_000_000 }
        XCTAssertEqual(failedSem.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(failedCount.withLock { $0 }, 1)

        output.stopAndWait(token: 2)
    }

    func testWatchdogInactiveWhenStoppedDuringWaitOrWhileStartingOrDetaching() {
        // Subcase A: Stop during the stall wait disarms watchdog cleanly.
        do {
            let fakeUptimeNs = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000)
            let clockReads = OSAllocatedUnfairLock<Int>(initialState: 0)
            let backend = FakeOutputBackend()
            backend.setDriveRenderCallbacks(false)
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

            let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let output = BlackHoleOutput(
                backend: backend,
                drainIntervalMs: 10,
                watchdogIntervalNs: 50_000_000,
                watchdogStallThresholdNs: 300_000_000,
                watchdogNowNs: {
                    clockReads.withLock { $0 += 1 }
                    return fakeUptimeNs.withLock { $0 }
                }
            )
            output.onState = { _, state in
                if case .failed = state { failedCount.withLock { $0 += 1 } }
            }

            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.state == .running })
            // Advance 150 ms (< 300 ms threshold), observe at least 1 watchdog tick, then stop.
            fakeUptimeNs.withLock { $0 += 150_000_000 }
            let readsBeforeStop = clockReads.withLock { $0 }
            XCTAssertTrue(waitUntil(timeout: 15.0) { clockReads.withLock { $0 >= readsBeforeStop + 1 } })
            output.stopAndWait(token: 2)
            XCTAssertEqual(output.state, .stopped)

            // Advance well past stall threshold and wait past multiple intervals: watchdog must NOT fire.
            fakeUptimeNs.withLock { $0 += 1_000_000_000 }
            usleep(150_000)
            XCTAssertEqual(output.state, .stopped)
            XCTAssertEqual(failedCount.withLock { $0 }, 0)
        }

        // Subcase B: Watchdog is NOT active while `.starting` (blocked open > threshold).
        do {
            let fakeUptimeNs = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000)
            let backend = FakeOutputBackend()
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])
            let openEntered = DispatchSemaphore(value: 0)
            let allowOpen = DispatchSemaphore(value: 0)
            backend.setOpenHook { _ in
                openEntered.signal()
                allowOpen.wait()
            }

            let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let output = BlackHoleOutput(
                backend: backend,
                drainIntervalMs: 10,
                watchdogIntervalNs: 50_000_000,
                watchdogStallThresholdNs: 150_000_000,
                watchdogNowNs: { fakeUptimeNs.withLock { $0 } }
            )
            output.onState = { _, state in
                if case .failed = state { failedCount.withLock { $0 += 1 } }
            }

            output.setRunning(true, token: 1)
            XCTAssertEqual(openEntered.wait(timeout: .now() + 15), .success)
            fakeUptimeNs.withLock { $0 += 1_000_000_000 }
            usleep(150_000)
            XCTAssertEqual(output.state, .starting)
            XCTAssertEqual(failedCount.withLock { $0 }, 0)

            output.stopAndWait(token: 2)
            allowOpen.signal()
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.testingIsQuiescent })
        }

        // Subcase C: Watchdog is NOT active while `.detachingRunningLoss` (blocked .willStop > threshold).
        do {
            let fakeUptimeNs = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000)
            let backend = FakeOutputBackend()
            backend.setDriveRenderCallbacks(false)
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])
            let willStopEntered = DispatchSemaphore(value: 0)
            let allowWillStop = DispatchSemaphore(value: 0)
            let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

            let output = BlackHoleOutput(
                backend: backend,
                drainIntervalMs: 10,
                watchdogIntervalNs: 50_000_000,
                watchdogStallThresholdNs: 150_000_000,
                watchdogNowNs: { fakeUptimeNs.withLock { $0 } }
            )
            output.onState = { _, state in
                if case .failed = state { failedCount.withLock { $0 += 1 } }
            }
            output.onStreamEvent = { event in
                if case .willStop = event {
                    willStopEntered.signal()
                    allowWillStop.wait()
                }
            }

            output.setRunning(true, token: 1)
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.state == .running })
            backend.setDevices([])
            backend.emitSystemEvent(.deviceListChanged)
            XCTAssertEqual(willStopEntered.wait(timeout: .now() + 15), .success)

            fakeUptimeNs.withLock { $0 += 1_000_000_000 }
            usleep(150_000)
            XCTAssertEqual(failedCount.withLock { $0 }, 0, "Watchdog must be inactive while detached")
            allowWillStop.signal()
            XCTAssertTrue(waitUntil(timeout: 15.0) { output.state == .deviceMissing && output.testingIsQuiescent })
            XCTAssertEqual(failedCount.withLock { $0 }, 0)
            output.stopAndWait(token: 2)
        }
    }

    func testWatchdogDoesNotFalseAlarmAcrossSleepLongerThanTwoSecondsOnNonSleepClock() {
        // Production default clock is CLOCK_UPTIME_RAW (does not advance during system sleep).
        // Simulate a >2 second wall-clock sleep where the uptime clock stays paused while ticks run.
        let fakeUptimeNs = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000)
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(false)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

        let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let failedSem = DispatchSemaphore(value: 0)
        let output = BlackHoleOutput(
            backend: backend,
            drainIntervalMs: 10,
            watchdogIntervalNs: 100_000_000,
            watchdogStallThresholdNs: BlackHoleOutput.watchdogStallThresholdNs,
            watchdogNowNs: { fakeUptimeNs.withLock { $0 } }
        )
        output.onState = { _, state in
            if case .failed = state {
                failedCount.withLock { $0 += 1 }
                failedSem.signal()
            }
        }

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil(timeout: 15.0) { output.state == .running })

        // Sleep >2 seconds in wall-clock time while uptime clock does not advance (simulating macOS sleep).
        usleep(2_300_000)
        XCTAssertEqual(output.state, .running, "Sleep >2s with paused uptime clock must NOT trigger a false alarm")
        XCTAssertEqual(failedCount.withLock { $0 }, 0)

        // Advance awake uptime by 1.5s (< 2s) -> still no false alarm.
        fakeUptimeNs.withLock { $0 += 1_500_000_000 }
        usleep(250_000)
        XCTAssertEqual(output.state, .running)
        XCTAssertEqual(failedCount.withLock { $0 }, 0)

        // Advance awake uptime past 2s with no callbacks -> now fires once.
        fakeUptimeNs.withLock { $0 += 600_000_000 }
        XCTAssertEqual(failedSem.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(failedCount.withLock { $0 }, 1)

        output.stopAndWait(token: 2)
    }

    func testWatchdogReadsClockBeforeCounterAndCancelsDetachIfCounterMovesBetweenReadings() {
        // Subcase A: Counter moves between the first stalled reading and the pre-detach recheck.
        // Also verifies the tick reads the clock before the first counter reading, cancels the failure,
        // resets the stall anchor, and still catches a genuine subsequent stall.
        do {
            struct WatchdogTestState: Sendable {
                var nowNs: UInt64 = 10_000_000_000
                var counter: UInt64 = 0
                var startClockReadDone = false
                var armedForStalledTick = false
                var firstReadDone = false
                var awaitingProgressResetClock = false
                var recoveryRecorded = false
                var postRecoveryClockReadsNeeded = 0
                var tickEvents: [String] = []
            }

            let state = OSAllocatedUnfairLock<WatchdogTestState>(initialState: WatchdogTestState())
            let backend = FakeOutputBackend()
            backend.setDriveRenderCallbacks(false)
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

            let outcomeSem = DispatchSemaphore(value: 0)
            let postRecoveryTicksSem = DispatchSemaphore(value: 0)
            let failedSem = DispatchSemaphore(value: 0)
            let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

            let output = BlackHoleOutput(
                backend: backend,
                drainIntervalMs: 10,
                watchdogIntervalNs: 50_000_000,
                watchdogStallThresholdNs: BlackHoleOutput.watchdogStallThresholdNs,
                watchdogNowNs: {
                    let result: (now: UInt64, signalOutcome: Bool, signalPostTicks: Bool) = state.withLock { st in
                        if !st.startClockReadDone {
                            st.startClockReadDone = true
                            let initial = st.nowNs
                            // Immediately advance fake uptime past threshold for the very first tick.
                            st.nowNs = 12_500_000_000
                            st.armedForStalledTick = true
                            return (initial, false, false)
                        }
                        if st.armedForStalledTick {
                            st.tickEvents.append("clock")
                            return (st.nowNs, false, false)
                        }
                        if st.awaitingProgressResetClock {
                            st.awaitingProgressResetClock = false
                            st.recoveryRecorded = true
                            return (st.nowNs, true, false)
                        }
                        var signalPost = false
                        if st.postRecoveryClockReadsNeeded > 0 {
                            st.postRecoveryClockReadsNeeded -= 1
                            if st.postRecoveryClockReadsNeeded == 0 {
                                signalPost = true
                            }
                        }
                        return (st.nowNs, false, signalPost)
                    }
                    if result.signalOutcome { outcomeSem.signal() }
                    if result.signalPostTicks { postRecoveryTicksSem.signal() }
                    return result.now
                },
                watchdogCallbackCount: {
                    state.withLock { st in
                        let current = st.counter
                        if st.armedForStalledTick {
                            st.tickEvents.append("count:\(current)")
                            if !st.firstReadDone {
                                // First reading observes stale count 0; render progress resumes before the second reading.
                                st.firstReadDone = true
                                st.counter &+= 1
                            } else {
                                // Second reading directly before detach observes moved count 1.
                                st.armedForStalledTick = false
                                st.awaitingProgressResetClock = true
                            }
                        }
                        return current
                    }
                }
            )
            defer {
                output.stopAndWait(token: 2)
            }

            output.onState = { _, newState in
                if case .failed = newState {
                    let count = failedCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if count == 1 {
                        outcomeSem.signal()
                        failedSem.signal()
                    }
                }
            }

            output.setRunning(true, token: 1)
            XCTAssertEqual(outcomeSem.wait(timeout: .now() + 5), .success)

            let snapshot = state.withLock { $0 }
            XCTAssertEqual(failedCount.withLock { $0 }, 0, "Counter moving between the two watchdog readings must cancel failure")
            XCTAssertTrue(snapshot.recoveryRecorded, "Watchdog must perform the pre-detach counter recheck and reset progress anchor")
            XCTAssertEqual(
                snapshot.tickEvents,
                ["clock", "count:0", "count:1"],
                "Watchdog tick must read clock before counter, then recheck counter directly before detach"
            )
            XCTAssertEqual(output.state, .running)
            XCTAssertEqual(backend.openedUnits.count, 1)
            XCTAssertTrue(backend.openedUnits[0].isStarted)
            XCTAssertEqual(backend.openedUnits[0].stopAndDisposeCallCount, 0)

            if failedCount.withLock({ $0 }) == 0 {
                // Advance uptime by 1.5s (< 2.0s threshold since recovery at 12.5s) and verify two ticks still do not fail.
                state.withLock { st in
                    st.nowNs = 14_000_000_000
                    st.postRecoveryClockReadsNeeded = 2
                }
                XCTAssertEqual(postRecoveryTicksSem.wait(timeout: .now() + 5), .success)
                XCTAssertEqual(output.state, .running)
                XCTAssertEqual(failedCount.withLock { $0 }, 0)

                // Advance uptime past 2.0s since recovery with counter genuinely stuck at 1 -> fires once.
                state.withLock { st in
                    st.nowNs = 14_600_000_000
                }
                XCTAssertEqual(failedSem.wait(timeout: .now() + 5), .success)
                XCTAssertEqual(failedCount.withLock { $0 }, 1)
            }
        }

        // Subcase B: Counter moves while/before the clock is read on a stalled tick (simulating
        // control-thread deschedule between old counter-first read and clock read).
        // With clock-before-counter, the very first counter reading already sees the resumed count.
        do {
            struct DescheduleState: Sendable {
                var nowNs: UInt64 = 10_000_000_000
                var counter: UInt64 = 0
                var startClockReadDone = false
                var armedForDescheduleTick = false
                var awaitingDescheduleCount = false
                var awaitingResetClock = false
                var recoveredOnFirstRead = false
                var tickEvents: [String] = []
            }

            let state = OSAllocatedUnfairLock<DescheduleState>(initialState: DescheduleState())
            let backend = FakeOutputBackend()
            backend.setDriveRenderCallbacks(false)
            backend.setDevices([makeBlackHoleDescriptor(id: 100, isAlive: true, sampleRate: 48_000)])

            let outcomeSem = DispatchSemaphore(value: 0)
            let failedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

            let output = BlackHoleOutput(
                backend: backend,
                drainIntervalMs: 10,
                watchdogIntervalNs: 50_000_000,
                watchdogStallThresholdNs: BlackHoleOutput.watchdogStallThresholdNs,
                watchdogNowNs: {
                    let result: (now: UInt64, signalOutcome: Bool) = state.withLock { st in
                        if !st.startClockReadDone {
                            st.startClockReadDone = true
                            let initial = st.nowNs
                            st.nowNs = 12_500_000_000
                            st.armedForDescheduleTick = true
                            return (initial, false)
                        }
                        if st.armedForDescheduleTick {
                            st.armedForDescheduleTick = false
                            st.awaitingDescheduleCount = true
                            st.tickEvents.append("clock")
                            // Render resumes by the time the clock read completes.
                            st.counter &+= 1
                            return (st.nowNs, false)
                        }
                        if st.awaitingResetClock {
                            st.awaitingResetClock = false
                            st.recoveredOnFirstRead = true
                            return (st.nowNs, true)
                        }
                        return (st.nowNs, false)
                    }
                    if result.signalOutcome { outcomeSem.signal() }
                    return result.now
                },
                watchdogCallbackCount: {
                    state.withLock { st in
                        let current = st.counter
                        if st.armedForDescheduleTick {
                            st.tickEvents.append("count:\(current)")
                        } else if st.awaitingDescheduleCount {
                            st.awaitingDescheduleCount = false
                            st.awaitingResetClock = true
                            st.tickEvents.append("count:\(current)")
                        }
                        return current
                    }
                }
            )
            defer {
                output.stopAndWait(token: 2)
            }

            output.onState = { _, newState in
                if case .failed = newState {
                    let count = failedCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if count == 1 {
                        outcomeSem.signal()
                    }
                }
            }

            output.setRunning(true, token: 1)
            XCTAssertEqual(outcomeSem.wait(timeout: .now() + 5), .success)

            let snapshot = state.withLock { $0 }
            XCTAssertEqual(failedCount.withLock { $0 }, 0, "Reading clock before counter must observe resumed render progress without failing")
            XCTAssertTrue(snapshot.recoveredOnFirstRead)
            XCTAssertEqual(snapshot.tickEvents, ["clock", "count:1"])
            XCTAssertEqual(output.state, .running)
            XCTAssertTrue(backend.openedUnits[0].isStarted)
        }
    }

    // MARK: - Linked App Helpers & DEBUG Resource Accounting

    func testStandaloneDetachPullAndWaitSynchronouslyStopsDrainAndEmitsWillStop() {
        let backend = FakeOutputBackend()
        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 5, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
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

    #if DEBUG
    func testDebugOutputAccountingTracksPullAndUnitLifecycle() {
        BlackHoleOutput.resetResourceHighWaterMarks()
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100, sampleRate: 48_000)])

        let output = BlackHoleOutput(backend: backend, drainIntervalMs: 5, watchdogNowNs: { 10_000_000_000 }, preferredRecheckIntervalNs: 60_000_000_000)
        let pullCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        output.setRunning(true, token: 1)
        XCTAssertTrue(waitUntil { output.state == .running })
        XCTAssertEqual(BlackHoleOutput.resourceCounters().runningOutputUnits, 1)

        output.replacePull { samples, frames, format in
            pullCount.withLock { $0 += 1 }
            memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
        }
        XCTAssertEqual(BlackHoleOutput.resourceCounters().installedPulls, 1)
        XCTAssertTrue(waitUntil { pullCount.withLock { $0 >= 3 } })

        // Replacing with a second pull keeps installedPulls at 1.
        output.replacePull { samples, frames, format in
            memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
        }
        XCTAssertEqual(BlackHoleOutput.resourceCounters().installedPulls, 1)

        output.detachPullAndWait()
        output.stopAndWait(token: 2)

        let counters = BlackHoleOutput.resourceCounters()
        XCTAssertEqual(counters.installedPulls, 0)
        XCTAssertEqual(counters.runningOutputUnits, 0)
        XCTAssertEqual(counters.activePullInvocations, 0)
        XCTAssertGreaterThanOrEqual(counters.maxInstalledPulls, 1)
        XCTAssertGreaterThanOrEqual(counters.maxRunningOutputUnits, 1)
        XCTAssertGreaterThanOrEqual(counters.maxActivePullInvocations, 1)
    }
    #endif
}
