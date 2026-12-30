// SPDX-License-Identifier: MIT

import CoreAudio
import Foundation
import os

/// Owns Core Audio HAL device-listener registration (`DeviceIsAlive`, `NominalSampleRate`,
/// `BufferFrameSize`) independently of the `openQueue` worker that opens/starts audio units.
///
/// Invariants:
/// - Owned by `BlackHoleOutput`, never by an individual worker attempt.
/// - As soon as a device is chosen or reported as returned, `watch(...)` installs listeners
///   on it (moving the watch off any previous device) and reads `isDeviceAlive` once
///   immediately after installation.
/// - The watch moves only when another device is chosen (or cleared on stop, dead-device
///   loss without replacement, Core Audio service restart, or teardown).
/// - Every `installDeviceListeners` call is matched by at most one `removeDeviceListeners`
///   call (and exactly one by stop/teardown), with zero duplicate installs or removals.
internal final class DeviceWatch: @unchecked Sendable {
    struct Target: Equatable, Sendable {
        let deviceID: AudioObjectID
        let serviceGeneration: UInt64
    }

    enum WatchOutcome: Equatable, Sendable {
        /// Listeners are active on the target device and liveness was read after installation
        /// (or re-read when already watching this exact device and service generation).
        case watching(alive: Bool)
        /// The watch was closed, cleared, moved elsewhere, or the caller declined adoption
        /// while installation was in flight; any freshly installed listener was removed.
        case superseded
    }

    private struct DesiredWatch: Equatable {
        let target: Target
        let epoch: UInt64
    }

    private struct InstalledWatch {
        let target: Target
        let registration: DeviceListenerRegistration
        let installID: UInt64
    }

    private struct InFlightInstall {
        let installID: UInt64
        let desired: DesiredWatch
        let revision: UInt64
    }

    private struct State {
        var closed: Bool = false
        var latestServiceGeneration: UInt64 = 0
        var revision: UInt64 = 0
        var nextEpoch: UInt64 = 0
        var nextInstallID: UInt64 = 0
        var desired: DesiredWatch? = nil
        var installed: InstalledWatch? = nil
        var inFlight: [UInt64: InFlightInstall] = [:]
    }

    private let backend: any OutputBackend
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    init(backend: any OutputBackend) {
        self.backend = backend
    }

    var currentTarget: Target? {
        lock.withLock { state in
            guard !state.closed else { return nil }
            if let installed = state.installed,
               installed.target.serviceGeneration >= state.latestServiceGeneration {
                return installed.target
            }
            if let desired = state.desired,
               desired.target.serviceGeneration >= state.latestServiceGeneration,
               state.inFlight.values.contains(where: { $0.desired == desired }) {
                return desired.target
            }
            return nil
        }
    }

    var watchedDeviceID: AudioObjectID? {
        currentTarget?.deviceID
    }

    func isWatching(deviceID: AudioObjectID, serviceGeneration: UInt64) -> Bool {
        lock.withLock { state in
            guard !state.closed, serviceGeneration >= state.latestServiceGeneration else {
                return false
            }
            let target = Target(deviceID: deviceID, serviceGeneration: serviceGeneration)
            if state.installed?.target == target {
                return true
            }
            if let desired = state.desired,
               desired.target == target,
               state.inFlight.values.contains(where: { $0.desired == desired }) {
                return true
            }
            return false
        }
    }

    /// Advances the minimum accepted audio service generation so stale installations are
    /// rejected before installing and any in-flight older-generation listener stops forwarding.
    func advanceServiceGeneration(_ serviceGeneration: UInt64) {
        lock.withLock { state in
            if serviceGeneration > state.latestServiceGeneration {
                state.latestServiceGeneration = serviceGeneration
            }
        }
    }

    /// Ensures `deviceID` (for `serviceGeneration`) is watched and reads its liveness once
    /// immediately after installation.
    func watch(
        deviceID: AudioObjectID,
        serviceGeneration: UInt64,
        handler: @escaping @Sendable (BackendEvent) -> Void,
        shouldAdopt: () -> Bool
    ) throws -> WatchOutcome {
        guard shouldAdopt() else { return .superseded }

        let target = Target(deviceID: deviceID, serviceGeneration: serviceGeneration)

        enum Plan {
            case closed
            case staleGeneration
            case alreadyInstalled
            case alreadyInFlight
            case install(installID: UInt64, desired: DesiredWatch, revision: UInt64)
        }

        let plan: Plan = lock.withLock { state in
            guard !state.closed else { return .closed }
            guard serviceGeneration >= state.latestServiceGeneration else {
                return .staleGeneration
            }
            if serviceGeneration > state.latestServiceGeneration {
                state.latestServiceGeneration = serviceGeneration
            }
            if state.installed?.target == target {
                state.revision &+= 1
                if state.desired?.target != target {
                    state.nextEpoch &+= 1
                    state.desired = DesiredWatch(target: target, epoch: state.nextEpoch)
                }
                return .alreadyInstalled
            }
            if let activeDesired = state.desired,
               activeDesired.target == target,
               state.inFlight.values.contains(where: { $0.desired == activeDesired }) {
                state.revision &+= 1
                return .alreadyInFlight
            }
            state.revision &+= 1
            let rev = state.revision
            state.nextEpoch &+= 1
            let myDesired = DesiredWatch(target: target, epoch: state.nextEpoch)
            state.nextInstallID &+= 1
            let myInstallID = state.nextInstallID
            state.desired = myDesired
            state.inFlight[myInstallID] = InFlightInstall(
                installID: myInstallID,
                desired: myDesired,
                revision: rev
            )
            return .install(installID: myInstallID, desired: myDesired, revision: rev)
        }

        switch plan {
        case .closed, .staleGeneration:
            return .superseded

        case .alreadyInstalled, .alreadyInFlight:
            guard shouldAdopt() else { return .superseded }
            let alive = backend.isDeviceAlive(deviceID: deviceID)
            return .watching(alive: alive)

        case .install(let myInstallID, let myDesired, let myRevision):
            let guardedHandler: @Sendable (BackendEvent) -> Void = { [weak self] event in
                guard let self else { return }
                let shouldDeliver: Bool = self.lock.withLock { state in
                    guard !state.closed,
                          serviceGeneration >= state.latestServiceGeneration else {
                        return false
                    }
                    if state.installed?.installID == myInstallID {
                        return true
                    }
                    if state.inFlight[myInstallID] != nil, state.desired == myDesired {
                        return true
                    }
                    return false
                }
                if shouldDeliver {
                    handler(event)
                }
            }

            let registration: DeviceListenerRegistration
            do {
                registration = try backend.installDeviceListeners(
                    deviceID: deviceID,
                    serviceGeneration: serviceGeneration,
                    handler: guardedHandler
                )
            } catch {
                let notifyCoalescedCaller: Bool = lock.withLock { state in
                    state.inFlight.removeValue(forKey: myInstallID)
                    guard state.desired == myDesired, state.installed?.target != target else {
                        return false
                    }
                    let coalesced = (state.revision != myRevision)
                    state.desired = nil
                    return coalesced
                }
                if notifyCoalescedCaller {
                    handler(.deviceIsAliveChanged(deviceID))
                }
                throw error
            }

            let callerStillWants = shouldAdopt()

            enum CommitAction {
                case adopted(previousToRemove: DeviceListenerRegistration?, adoptedForNewerCaller: Bool)
                case removeFresh
            }

            let commitAction: CommitAction = lock.withLock { state in
                state.inFlight.removeValue(forKey: myInstallID)

                guard !state.closed,
                      serviceGeneration >= state.latestServiceGeneration,
                      state.desired == myDesired else {
                    return .removeFresh
                }

                let newerCallerCoalesced = (state.revision != myRevision)
                if !newerCallerCoalesced && !callerStillWants {
                    state.desired = nil
                    return .removeFresh
                }

                let prevRegistration = state.installed?.registration
                state.installed = InstalledWatch(
                    target: target,
                    registration: registration,
                    installID: myInstallID
                )
                return .adopted(
                    previousToRemove: prevRegistration,
                    adoptedForNewerCaller: newerCallerCoalesced
                )
            }

            switch commitAction {
            case .removeFresh:
                backend.removeDeviceListeners(registration)
                return .superseded

            case .adopted(let previousToRemove, let adoptedForNewerCaller):
                if let prevRegistration = previousToRemove {
                    backend.removeDeviceListeners(prevRegistration)
                }
                // Read liveness once immediately after installing the alive listener so any
                // loss that occurred just before installation is caught immediately.
                let alive = backend.isDeviceAlive(deviceID: deviceID)
                if adoptedForNewerCaller && !alive {
                    handler(.deviceIsAliveChanged(deviceID))
                }
                if !callerStillWants {
                    return .superseded
                }
                return .watching(alive: alive)
            }
        }
    }

    /// Moves off any watched device and removes its HAL listeners.
    func clear() {
        let toRemove: DeviceListenerRegistration? = lock.withLock { state in
            state.revision &+= 1
            state.desired = nil
            let existing = state.installed?.registration
            state.installed = nil
            return existing
        }
        if let registration = toRemove {
            backend.removeDeviceListeners(registration)
        }
    }

    /// Removes HAL listeners only if `deviceID` is the currently watched device.
    func clearIfWatching(_ deviceID: AudioObjectID) {
        let toRemove: DeviceListenerRegistration? = lock.withLock { state in
            guard let installed = state.installed, installed.target.deviceID == deviceID else {
                if state.desired?.target.deviceID == deviceID {
                    state.revision &+= 1
                    state.desired = nil
                }
                return nil
            }
            state.revision &+= 1
            if state.desired?.target == installed.target {
                state.desired = nil
            }
            state.installed = nil
            return installed.registration
        }
        if let registration = toRemove {
            backend.removeDeviceListeners(registration)
        }
    }

    /// Permanently closes the watch on teardown/deinit, removing any installed listeners
    /// and guaranteeing any concurrent in-flight installation removes itself on return.
    func close() {
        let toRemove: DeviceListenerRegistration? = lock.withLock { state in
            state.closed = true
            state.revision &+= 1
            state.desired = nil
            let existing = state.installed?.registration
            state.installed = nil
            return existing
        }
        if let registration = toRemove {
            backend.removeDeviceListeners(registration)
        }
    }
}
