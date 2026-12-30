// SPDX-License-Identifier: MIT
import Foundation

/// Minimal seam between the Live Activity ("Floating window" button) and the Picture-in-Picture
/// floating control (`FloatingControlController` on branch `next`).
///
/// On branch `next`, a small adapter wraps `FloatingControlController`
/// (`isPictureInPictureSupported`, `isPictureInPicturePossible`, `isWindowOpen`,
/// `openFloatingWindow() -> Void`) and returns `true` from `requestOpenFloatingWindow()` only when
/// the window is already open or Picture-in-Picture startup was initiated.
@MainActor
public protocol FloatingWindowControlling: AnyObject {
    /// Whether Picture-in-Picture is supported on this device.
    var isFloatingWindowSupported: Bool { get }
    /// Whether the floating Picture-in-Picture window is currently open (active or suspended).
    var isFloatingWindowOpen: Bool { get }

    /// Attempts to open the floating Picture-in-Picture window now.
    ///
    /// Returns `true` if the window is already open or start was initiated; returns `false` if PiP
    /// cannot start right now (for example, while the app is still transitioning to foreground or
    /// the host layer is not yet ready).
    @discardableResult
    func requestOpenFloatingWindow() -> Bool
}

/// Owns a pending "Floating window" open request scoped to a single capture epoch.
///
/// Rules enforced:
/// - Every pending request records the capture `epoch` it belongs to.
/// - Any stop (`wanted == false`) OR epoch change (including coalesced Stop/Start transitions where
///   `wanted` stays `true`) immediately clears the pending request so an old tap can never open the
///   floating window for a newer session.
/// - Requests expire automatically after `maxAgeMs` (default 3 seconds).
@MainActor
public final class FloatingWindowOpenCoordinator {
    public struct PendingRequest: Equatable, Sendable {
        public let epoch: UInt64
        public let requestedAtMs: UInt64

        public init(epoch: UInt64, requestedAtMs: UInt64) {
            self.epoch = epoch
            self.requestedAtMs = requestedAtMs
        }
    }

    public static let defaultMaxAgeMs: UInt64 = 3_000

    public weak var controller: (any FloatingWindowControlling)?
    public private(set) var pendingRequest: PendingRequest?

    private let nowMs: () -> UInt64
    private let isAppActive: () -> Bool
    private let maxAgeMs: UInt64

    public init(
        nowMs: @escaping () -> UInt64,
        isAppActive: @escaping () -> Bool,
        maxAgeMs: UInt64 = FloatingWindowOpenCoordinator.defaultMaxAgeMs
    ) {
        self.nowMs = nowMs
        self.isAppActive = isAppActive
        self.maxAgeMs = maxAgeMs
    }

    public var hasPendingRequest: Bool {
        pendingRequest != nil
    }

    /// Requests opening the floating window for `expectedEpoch`.
    /// Returns `true` if opened immediately; queues a pending request scoped to `expectedEpoch`
    /// if the app is still foregrounding or the floating controller is not ready yet.
    @discardableResult
    public func requestOpen(
        expectedEpoch: UInt64,
        currentEpoch: UInt64,
        wanted: Bool
    ) -> Bool {
        guard wanted, expectedEpoch == currentEpoch else {
            pendingRequest = nil
            return false
        }
        if let controller, !controller.isFloatingWindowSupported {
            pendingRequest = nil
            return false
        }
        if isAppActive(),
           let controller,
           controller.requestOpenFloatingWindow()
        {
            pendingRequest = nil
            return true
        }
        pendingRequest = PendingRequest(epoch: expectedEpoch, requestedAtMs: nowMs())
        return false
    }

    /// Clears any pending request if capture stopped or moved to a different capture epoch.
    public func reconcile(currentEpoch: UInt64, wanted: Bool) {
        guard let pending = pendingRequest else { return }
        guard wanted, pending.epoch == currentEpoch else {
            pendingRequest = nil
            return
        }
    }

    /// Reconciles against the latest capture epoch and attempts to open the floating window if
    /// the app is active and the pending request has not expired.
    @discardableResult
    public func drainIfPossible(currentEpoch: UInt64, wanted: Bool) -> Bool {
        reconcile(currentEpoch: currentEpoch, wanted: wanted)
        guard let pending = pendingRequest else { return false }
        let now = nowMs()
        if now >= pending.requestedAtMs, (now - pending.requestedAtMs) > maxAgeMs {
            pendingRequest = nil
            return false
        }
        guard isAppActive(), let controller else { return false }
        if !controller.isFloatingWindowSupported {
            pendingRequest = nil
            return false
        }
        if controller.requestOpenFloatingWindow() {
            pendingRequest = nil
            return true
        }
        return false
    }

    public func clear() {
        pendingRequest = nil
    }
}
