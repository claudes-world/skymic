// SPDX-License-Identifier: MIT

import Foundation

/// Prevents route-change feedback loops caused by repeatedly calling `AVAudioSession.setPreferredInput`.
public struct PreferredInputLoopGuard: Equatable, Sendable {
    public static let defaultCooldownSeconds: Double = 2.0
    public static let defaultMaxAttemptsPerRoute: Int = 2
    public static let defaultWindowSeconds: Double = 10.0
    public static let defaultMaxAttemptsInWindow: Int = 5

    public let cooldownSeconds: Double
    public let maxAttemptsPerRoute: Int
    public let windowSeconds: Double
    public let maxAttemptsInWindow: Int

    public private(set) var lastAttemptTime: Double?
    public private(set) var lastDesiredUID: String?
    public private(set) var attemptsForCurrentRoute: Int = 0
    public private(set) var recentAttemptTimes: [Double] = []
    public private(set) var suppressedCount: Int = 0

    public init(
        cooldownSeconds: Double = PreferredInputLoopGuard.defaultCooldownSeconds,
        maxAttemptsPerRoute: Int = PreferredInputLoopGuard.defaultMaxAttemptsPerRoute,
        windowSeconds: Double = PreferredInputLoopGuard.defaultWindowSeconds,
        maxAttemptsInWindow: Int = PreferredInputLoopGuard.defaultMaxAttemptsInWindow
    ) {
        self.cooldownSeconds = cooldownSeconds
        self.maxAttemptsPerRoute = maxAttemptsPerRoute
        self.windowSeconds = windowSeconds
        self.maxAttemptsInWindow = maxAttemptsInWindow
    }

    /// Decides whether calling `setPreferredInput(desiredUID)` is safe and necessary.
    ///
    /// - Parameters:
    ///   - desiredUID: The port UID we want preferred (`nil` to clear preference).
    ///   - currentInputUID: The currently active input port UID, if any.
    ///   - currentPreferredUID: The currently set `preferredInput?.uid`, if any.
    ///   - isTopologyChange: `true` for activation, user settings change, or device attach/detach;
    ///     `false` for category/override/unknown route-change notifications that may be self-triggered.
    ///   - now: Monotonic timestamp in seconds.
    /// - Returns: `true` if `setPreferredInput` should be called now, `false` if skipped or suppressed.
    public mutating func shouldApply(
        desiredUID: String?,
        currentInputUID: String?,
        currentPreferredUID: String?,
        isTopologyChange: Bool,
        now: Double
    ) -> Bool {
        guard now.isFinite else { return false }

        if isTopologyChange {
            attemptsForCurrentRoute = 0
            lastAttemptTime = nil
            lastDesiredUID = nil
        }

        // Already satisfied: no change required.
        if let desiredUID {
            if currentPreferredUID == desiredUID && currentInputUID == desiredUID {
                return false
            }
        } else if currentPreferredUID == nil {
            return false
        }

        recentAttemptTimes.removeAll { now - $0 >= windowSeconds }

        if !isTopologyChange {
            if lastDesiredUID == desiredUID && attemptsForCurrentRoute >= maxAttemptsPerRoute {
                suppressedCount += 1
                return false
            }
            if let last = lastAttemptTime,
               lastDesiredUID == desiredUID,
               (now - last) < cooldownSeconds {
                suppressedCount += 1
                return false
            }
        }

        guard recentAttemptTimes.count < maxAttemptsInWindow else {
            suppressedCount += 1
            return false
        }

        if lastDesiredUID != desiredUID {
            attemptsForCurrentRoute = 0
        }
        lastDesiredUID = desiredUID
        lastAttemptTime = now
        attemptsForCurrentRoute += 1
        recentAttemptTimes.append(now)
        return true
    }

    public mutating func reset() {
        lastAttemptTime = nil
        lastDesiredUID = nil
        attemptsForCurrentRoute = 0
        recentAttemptTimes.removeAll()
        suppressedCount = 0
    }
}
