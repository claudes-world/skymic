// SPDX-License-Identifier: MIT AND Apache-2.0

import Foundation

// Bounded restart policy for iPad microphone capture.
// Adapted from Sill (https://github.com/Saffsanity/sill, iOSClient/DeviceMicrophone.swift,
// Copyright 2026 Noah Saffer, licensed under the Apache License, Version 2.0).
// Changed for SkyMic: added stall threshold helpers, foreground window reset,
// consistent automatic-rebuild budgeting, and separate accounting for scheduled retries,
// cancelled retries, actual unit restarts, and successful recoveries.
// See LICENSE, LICENSES/Apache-2.0.txt, NOTICE, and THIRD-PARTY.md.

public struct RestartPolicy: Equatable, Sendable {
    public static let defaultMaxRestartsInWindow = 5
    public static let defaultWindowSeconds: Double = 10.0
    public static let defaultInitialDelaySeconds: Double = 0.1
    public static let defaultSilentStartTimeoutSeconds: Double = 2.0
    public static let defaultMaxConsecutiveSilentStarts = 2
    public static let defaultStallThresholdSeconds: Double = 1.0
    public static let defaultInterruptionRetryIntervalSeconds: Double = 5.0

    public let maxRestartsInWindow: Int
    public let windowSeconds: Double
    public let initialDelaySeconds: Double
    public let silentStartTimeoutSeconds: Double
    public let maxConsecutiveSilentStarts: Int
    public let stallThresholdSeconds: Double

    public private(set) var recentRestartTimes: [Double] = []
    public private(set) var consecutiveSilentStarts: Int = 0

    /// Number of delayed retries scheduled via `requestRestart` / `requestRestartAfterSilence`.
    public private(set) var scheduledRetries: Int = 0
    /// Number of scheduled retries cancelled before a replacement unit was started.
    public private(set) var cancelledRetries: Int = 0
    /// Number of replacement audio unit starts actually attempted (excluding initial session start and cancelled retries).
    public private(set) var actualUnitRestarts: Int = 0
    /// Number of replacement audio unit starts that subsequently delivered fresh audio callbacks.
    public private(set) var successfulRecoveries: Int = 0
    /// Legacy alias for `actualUnitRestarts` (actual restarts performed).
    public var totalRestarts: Int { actualUnitRestarts }
    public private(set) var attemptNumber: Int = 1

    public init(
        maxRestartsInWindow: Int = RestartPolicy.defaultMaxRestartsInWindow,
        windowSeconds: Double = RestartPolicy.defaultWindowSeconds,
        initialDelaySeconds: Double = RestartPolicy.defaultInitialDelaySeconds,
        silentStartTimeoutSeconds: Double = RestartPolicy.defaultSilentStartTimeoutSeconds,
        maxConsecutiveSilentStarts: Int = RestartPolicy.defaultMaxConsecutiveSilentStarts,
        stallThresholdSeconds: Double = RestartPolicy.defaultStallThresholdSeconds
    ) {
        self.maxRestartsInWindow = maxRestartsInWindow
        self.windowSeconds = windowSeconds
        self.initialDelaySeconds = initialDelaySeconds
        self.silentStartTimeoutSeconds = silentStartTimeoutSeconds
        self.maxConsecutiveSilentStarts = maxConsecutiveSilentStarts
        self.stallThresholdSeconds = stallThresholdSeconds
    }

    /// Requests permission to schedule a delayed restart at `now` (monotonic seconds).
    /// Returns the delay in seconds before starting again (0.1s, 0.2s, 0.4s, 0.8s, 1.6s),
    /// or `nil` if the sliding-window budget is exhausted.
    /// Does NOT increment `actualUnitRestarts` until the replacement unit actually starts.
    public mutating func requestRestart(at now: Double) -> Double? {
        guard now.isFinite else { return nil }
        recentRestartTimes.removeAll { now - $0 >= windowSeconds }
        guard recentRestartTimes.count < maxRestartsInWindow else { return nil }
        recentRestartTimes.append(now)
        scheduledRetries += 1
        attemptNumber += 1
        return initialDelaySeconds * pow(2.0, Double(recentRestartTimes.count - 1))
    }

    /// Requests permission for an immediate automatic rebuild (such as a route sample-rate change,
    /// max-frames resize, or automatic resume) against the same sliding-window budget.
    /// Returns `true` if allowed, `false` if the rolling budget is exhausted.
    public mutating func requestImmediateRebuild(at now: Double) -> Bool {
        guard now.isFinite else { return false }
        recentRestartTimes.removeAll { now - $0 >= windowSeconds }
        guard recentRestartTimes.count < maxRestartsInWindow else { return false }
        recentRestartTimes.append(now)
        attemptNumber += 1
        return true
    }

    /// Requests a restart after a start produced no input callback within `silentStartTimeoutSeconds`.
    /// Fails after `maxConsecutiveSilentStarts` consecutive silent starts, or if the sliding-window budget is spent.
    public mutating func requestRestartAfterSilence(at now: Double) -> Double? {
        guard consecutiveSilentStarts < maxConsecutiveSilentStarts else { return nil }
        consecutiveSilentStarts += 1
        return requestRestart(at: now)
    }

    /// Records that a scheduled retry was cancelled before its replacement unit could start.
    public mutating func recordScheduledRetryCancelled() {
        cancelledRetries += 1
    }

    /// Records that a replacement audio unit actually attempted to start.
    public mutating func recordReplacementUnitStart() {
        actualUnitRestarts += 1
    }

    /// Records that a replacement audio unit produced a fresh audio callback and recovered capture.
    public mutating func recordSuccessfulRecovery() {
        successfulRecoveries += 1
    }

    /// Records that at least one audio callback arrived after the latest start.
    public mutating func recordAudioReceived() {
        consecutiveSilentStarts = 0
    }

    /// Resets the sliding window and silent-start streak (e.g., when returning to the foreground)
    /// while preserving cumulative session restart counts.
    public mutating func resetWindow() {
        recentRestartTimes.removeAll()
        consecutiveSilentStarts = 0
    }

    /// Resets all policy state for a fresh capture session.
    public mutating func resetAll() {
        recentRestartTimes.removeAll()
        consecutiveSilentStarts = 0
        scheduledRetries = 0
        cancelledRetries = 0
        actualUnitRestarts = 0
        successfulRecoveries = 0
        attemptNumber = 1
    }

    /// Returns `true` when audio callbacks have been silent for strictly longer than `stallThresholdSeconds`.
    public func isStalled(lastCallbackAt: Double, now: Double) -> Bool {
        guard lastCallbackAt.isFinite, now.isFinite else { return false }
        return (now - lastCallbackAt) > stallThresholdSeconds
    }

    /// Returns `true` when no callback has arrived within `silentStartTimeoutSeconds` of start.
    public func isSilentStartExpired(startedAt: Double, now: Double) -> Bool {
        guard startedAt.isFinite, now.isFinite else { return false }
        return (now - startedAt) >= silentStartTimeoutSeconds
    }
}
