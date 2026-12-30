// SPDX-License-Identifier: MIT

import CoreAudio
import Foundation
import os

/// Identifies a unique Core Audio device listener target scoped to a specific daemon generation.
internal struct WatchTarget: Hashable, Sendable {
    let deviceID: AudioObjectID
    let serviceGeneration: UInt64
}

/// Owned resource representing a single backend `DeviceListenerRegistration`.
///
/// Invariants (R3):
/// - Identified by its own unique `DeviceListenerRegistration`, never by `deviceID` alone.
/// - Removed through one idempotent path (`remove()`), with a `deinit` safety net so an
///   orphaned registration cannot leak even across abrupt owner teardown.
internal final class ListenerResource: @unchecked Sendable {
    let target: WatchTarget
    let registration: DeviceListenerRegistration

    private let backend: any OutputBackend
    private let forwardingEnabled: OSAllocatedUnfairLock<Bool>
    private let removed = OSAllocatedUnfairLock<Bool>(initialState: false)

    init(
        target: WatchTarget,
        registration: DeviceListenerRegistration,
        backend: any OutputBackend,
        forwardingEnabled: OSAllocatedUnfairLock<Bool>
    ) {
        self.target = target
        self.registration = registration
        self.backend = backend
        self.forwardingEnabled = forwardingEnabled
    }

    func remove() {
        forwardingEnabled.withLock { $0 = false }
        let shouldRemove: Bool = removed.withLock { alreadyRemoved in
            guard !alreadyRemoved else { return false }
            alreadyRemoved = true
            return true
        }
        if shouldRemove {
            backend.removeDeviceListeners(registration)
        }
    }

    deinit {
        remove()
    }
}

/// Single-owner (`controlQueue`-confined) manager of Core Audio HAL device-listener
/// registrations (`DeviceIsAlive`, `NominalSampleRate`, `BufferFrameSize`).
///
/// Invariants (R1 + R3):
/// - Mutated exclusively by `controlQueue` (and on teardown after `controlQueue` serialization).
/// - Workers never mutate watch state; they install via `OutputBackend` and return a
///   `ListenerResource` to `controlQueue`, which either adopts it (matching current attempt ID
///   and service generation) or cleans it up via `ListenerResource.remove()`.
/// - Tracks every in-flight installation by `WatchTarget(deviceID, serviceGeneration)` until
///   the worker finishes and either adopts or removes its registration, guaranteeing at most
///   one installation per target in flight—including across `stop` followed by `start`.
internal final class DeviceWatch {
    private struct InFlightInstall {
        let attemptID: UInt64
        let target: WatchTarget
        let forwardingEnabled: OSAllocatedUnfairLock<Bool>
    }

    private(set) var installed: ListenerResource? = nil
    private var inFlightByTarget: [WatchTarget: InFlightInstall] = [:]
    private(set) var serviceGeneration: UInt64 = 0
    private(set) var closed: Bool = false

    var currentTarget: WatchTarget? {
        guard !closed else { return nil }
        guard let installed, installed.target.serviceGeneration >= serviceGeneration else {
            return nil
        }
        return installed.target
    }

    var watchedDeviceID: AudioObjectID? {
        currentTarget?.deviceID
    }

    var watchedRegistrationID: UInt64? {
        guard !closed else { return nil }
        guard let installed, installed.target.serviceGeneration >= serviceGeneration else {
            return nil
        }
        return installed.registration.id
    }

    func isWatching(deviceID: AudioObjectID, serviceGeneration: UInt64) -> Bool {
        guard !closed, serviceGeneration >= self.serviceGeneration else {
            return false
        }
        return installed?.target == WatchTarget(deviceID: deviceID, serviceGeneration: serviceGeneration)
    }

    func hasInFlightInstall(for target: WatchTarget) -> Bool {
        inFlightByTarget[target] != nil
    }

    /// Advances the accepted audio service generation, immediately silencing any older-generation
    /// in-flight installations and removing any older-generation installed watch.
    func advanceServiceGeneration(_ newGeneration: UInt64) {
        guard newGeneration > serviceGeneration else { return }
        serviceGeneration = newGeneration
        for (_, flight) in inFlightByTarget where flight.target.serviceGeneration < newGeneration {
            flight.forwardingEnabled.withLock { $0 = false }
        }
        if let cur = installed, cur.target.serviceGeneration < newGeneration {
            installed = nil
            cur.remove()
        }
    }

    /// Reserves the single in-flight installation slot for `target`.
    /// Returns the forwarding gate flag to capture in the backend listener handler, or `nil` if
    /// closed, stale generation, already installed on `target`, or another install for `target`
    /// is already in flight.
    func beginInstall(
        attemptID: UInt64,
        target: WatchTarget
    ) -> OSAllocatedUnfairLock<Bool>? {
        guard !closed,
              target.serviceGeneration == serviceGeneration,
              installed?.target != target,
              inFlightByTarget[target] == nil else {
            return nil
        }
        let forwardingEnabled = OSAllocatedUnfairLock<Bool>(initialState: true)
        inFlightByTarget[target] = InFlightInstall(
            attemptID: attemptID,
            target: target,
            forwardingEnabled: forwardingEnabled
        )
        return forwardingEnabled
    }

    /// Completes an in-flight installation.
    ///
    /// Releases `target`'s in-flight slot (when matching `attemptID`), and adopts `resource` ONLY
    /// when `adopt == true`, `!closed`, and `target.serviceGeneration == serviceGeneration`.
    /// Otherwise `resource` is strictly cleaned up via `resource.remove()` without touching any
    /// currently installed watch (R3).
    @discardableResult
    func finishInstall(
        attemptID: UInt64,
        target: WatchTarget,
        resource: ListenerResource?,
        adopt: Bool
    ) -> Bool {
        if let existing = inFlightByTarget[target], existing.attemptID == attemptID {
            inFlightByTarget.removeValue(forKey: target)
        }
        guard let resource else { return false }
        guard adopt,
              !closed,
              target.serviceGeneration == serviceGeneration else {
            resource.remove()
            return false
        }
        if let prev = installed, prev.registration != resource.registration {
            installed = nil
            prev.remove()
        }
        installed = resource
        return true
    }

    /// Disables event forwarding on in-flight installations whose attempt ID is superseded while
    /// preserving their `inFlightByTarget` reservations until their workers finish cleanup.
    func silenceInFlight(notMatchingAttemptID currentAttemptID: UInt64?) {
        for (_, flight) in inFlightByTarget where flight.attemptID != currentAttemptID {
            flight.forwardingEnabled.withLock { $0 = false }
        }
    }

    /// Removes the currently installed watch resource (if any) and silences all in-flight
    /// installations while keeping `inFlightByTarget` intact until their workers complete cleanup.
    func clearInstalled() {
        silenceInFlight(notMatchingAttemptID: nil)
        if let cur = installed {
            installed = nil
            cur.remove()
        }
    }

    /// Permanently closes the watch on teardown/deinit.
    func close() {
        closed = true
        clearInstalled()
    }
}
