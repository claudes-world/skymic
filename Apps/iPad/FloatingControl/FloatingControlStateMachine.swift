// SPDX-License-Identifier: MIT
import Foundation

/// Lifecycle phase of the system `AVPictureInPictureController`.
public enum FloatingPiPLifecycle: Equatable, Sendable {
    case inactive
    case starting
    case active
    case stopping
}

/// Deterministic effects emitted by `FloatingControlStateMachine` for the AVKit shell to execute.
public struct FloatingStateEffects: Equatable, Sendable {
    /// Non-nil only when something visible changed (respecting the 5 Hz level/waveform throttle).
    public var renderFrame: FloatingFrameSpec?
    /// Non-nil when a level/waveform update was deferred by the 5 Hz throttle and needs a trailing wake-up.
    public var scheduleLevelTimerDelayNs: UInt64?
    /// True when any pending trailing level timer should be cancelled.
    public var cancelLevelTimer: Bool
    /// Non-nil when a failed/deferred frame enqueue needs a bounded backoff retry timer.
    public var scheduleFrameRetryDelayNs: UInt64?
    /// True when any pending frame retry timer should be cancelled.
    public var cancelFrameRetryTimer: Bool
    /// True when the shell should observe `requestMediaDataWhenReady` on the video renderer.
    public var requestMediaDataWhenReady: Bool
    /// Non-nil when an armed two-tap unmute needs a 10 s expiry timer.
    public var scheduleUnmuteArmTimeoutDelayNs: UInt64?
    /// True when any pending two-tap arm expiry timer should be cancelled.
    public var cancelUnmuteArmTimeoutTimer: Bool
    /// Non-nil when the 1,500 ms post-open guard needs an expiry notification to refresh UI eligibility.
    public var schedulePostOpenGuardExpiryDelayNs: UInt64?
    /// True when any pending post-open guard expiry timer should be cancelled.
    public var cancelPostOpenGuardTimer: Bool
    /// The single domain output: request the owner to set mute `true` or `false`.
    public var requestMuted: Bool?
    /// Structured mute action carrying origin and two-tap confirmation.
    public var muteAction: FloatingMuteAction?
    /// True when AVKit should re-query `pictureInPictureControllerIsPlaybackPaused(_:)`.
    public var invalidatePlaybackState: Bool
    /// Optional structured description of what the state machine decided for a callback log entry.
    public var callbackAction: String?

    public init(
        renderFrame: FloatingFrameSpec? = nil,
        scheduleLevelTimerDelayNs: UInt64? = nil,
        cancelLevelTimer: Bool = false,
        scheduleFrameRetryDelayNs: UInt64? = nil,
        cancelFrameRetryTimer: Bool = false,
        requestMediaDataWhenReady: Bool = false,
        scheduleUnmuteArmTimeoutDelayNs: UInt64? = nil,
        cancelUnmuteArmTimeoutTimer: Bool = false,
        schedulePostOpenGuardExpiryDelayNs: UInt64? = nil,
        cancelPostOpenGuardTimer: Bool = false,
        requestMuted: Bool? = nil,
        muteAction: FloatingMuteAction? = nil,
        invalidatePlaybackState: Bool = false,
        callbackAction: String? = nil
    ) {
        self.renderFrame = renderFrame
        self.scheduleLevelTimerDelayNs = scheduleLevelTimerDelayNs
        self.cancelLevelTimer = cancelLevelTimer
        self.scheduleFrameRetryDelayNs = scheduleFrameRetryDelayNs
        self.cancelFrameRetryTimer = cancelFrameRetryTimer
        self.requestMediaDataWhenReady = requestMediaDataWhenReady
        self.scheduleUnmuteArmTimeoutDelayNs = scheduleUnmuteArmTimeoutDelayNs
        self.cancelUnmuteArmTimeoutTimer = cancelUnmuteArmTimeoutTimer
        self.schedulePostOpenGuardExpiryDelayNs = schedulePostOpenGuardExpiryDelayNs
        self.cancelPostOpenGuardTimer = cancelPostOpenGuardTimer
        self.requestMuted = requestMuted
        self.muteAction = muteAction
        self.invalidatePlaybackState = invalidatePlaybackState
        self.callbackAction = callbackAction
    }

    public static let none = FloatingStateEffects()
}

/// Pure, clock-injected state machine governing:
/// - Confirmed-only display state (`MIC ON`, `MUTED`, `PAUSED`, `OFF`)
/// - Committed-only rendered-frame cache with bounded backoff retry on allocation, readiness,
///   or asynchronous decode failure (stopping retries while backgrounded with the window closed)
/// - Playback pause/play mapping (`playing == unmuted`, `paused == muted`)
/// - Visible-change-only frame redraws with a strict <= 5 Hz throttle on level/waveform updates
/// - Unconditional immediate mute on `setPlaying(false)` in every state, passing unchanged values
///   through for order tracking. Closing the window never unmutes by itself.
/// - Strict Play (`setPlaying(true)`) rules:
///   (a) After an interruption, media reset, or window suspension: first Play only arms
///       (`MUTED` + `TAP AGAIN TO UNMUTE`); second Play in `[300 ms, 10 s]` unmutes; after 10 s
///       it starts over; any new event of these kinds takes arming back.
///   (b) After the window opens (by user or leaving the app): Play is refused for 1,500 ms;
///       afterwards one Play is enough unless (a) applies.
///   (c) Mute always works, at once, in every state.
public struct FloatingControlStateMachine: Equatable, Sendable {
    /// At most 5 level/waveform redraws per second (200 ms minimum spacing).
    public static let levelUpdateMinIntervalNs: UInt64 = 200_000_000

    /// Post-open guard window (1,500 ms) refusing Play after the window opens (by user or system).
    public static let postOpenUnmuteGuardNs: UInt64 = 1_500_000_000

    /// Minimum spacing (300 ms) between the arming first Play and the unmuting second Play.
    public static let twoTapMinIntervalNs: UInt64 = 300_000_000

    /// Maximum spacing (10 s) between the arming first Play and the unmuting second Play.
    public static let twoTapMaxIntervalNs: UInt64 = 10_000_000_000

    /// Small margin added to the disarm timer so an exact 10.000 s second Play is always valid.
    public static let twoTapExpiryTimerSlackNs: UInt64 = 5_000_000

    /// Validity window matching an explicit `openFloatingWindow()` call to the upcoming `willStart`.
    public static let userInitiatedStartWindowNs: UInt64 = 5_000_000_000

    /// Quiet window after an asynchronous decode failure before a healthy enqueue resets retry backoff.
    public static let decodeFailureRecoveryWindowNs: UInt64 = 2_000_000_000

    /// Bounded backoff delays for retrying failed or not-ready frame enqueues (50 ms -> 1,000 ms cap).
    public static let frameRetryBackoffScheduleNs: [UInt64] = [
        50_000_000,
        100_000_000,
        250_000_000,
        500_000_000,
        1_000_000_000,
    ]

    public private(set) var isEnabled: Bool = false
    public private(set) var isSupported: Bool = true
    public private(set) var confirmedInput: FloatingControlInput = .off
    public private(set) var pipLifecycle: FloatingPiPLifecycle = .inactive
    public private(set) var isSuspended: Bool = false
    public private(set) var isAudioInterrupted: Bool = false
    public private(set) var isAppInBackground: Bool = false
    public private(set) var lastFailureMessage: String?

    /// Outstanding mute request emitted to an async owner and not yet confirmed back via `applyConfirmedInput`.
    public private(set) var pendingRequestedMuted: Bool?

    /// Last frame *confirmed enqueued* into the video renderer (nil when cleared or not yet enqueued).
    public private(set) var lastRenderedFrame: FloatingFrameSpec?
    /// Newest desired frame awaiting successful enqueue (replaces older unrendered specs).
    public private(set) var pendingFrame: FloatingFrameSpec?
    /// Real-level history committed with the last successfully enqueued `.micOn` frame.
    public private(set) var committedWaveformHistory: [UInt8] = Array(
        repeating: 0,
        count: FloatingFrameSpec.waveformSampleCount
    )
    public private(set) var lastLevelFrameTimeNs: UInt64?
    public private(set) var hasPendingLevelTimer: Bool = false
    public private(set) var hasPendingFrameRetryTimer: Bool = false
    public private(set) var frameRetryAttempt: Int = 0
    /// Monotonic time of the most recent asynchronous decode failure (keeps backoff monotonic across retries).
    public private(set) var lastDecodeFailureTimeNs: UInt64?

    /// Deadline until which `setPlaying(true)` is refused after the window opens (1,500 ms).
    public private(set) var postOpenGuardUntilNs: UInt64?
    public private(set) var hasPendingPostOpenGuardTimer: Bool = false

    /// Set after an audio interruption, media services reset, or PiP suspension.
    /// While `true`, the first Play only arms (`TAP AGAIN TO UNMUTE`); a second Play in `[300 ms, 10 s]` unmutes.
    public private(set) var requiresTwoTapUnmute: Bool = false
    public private(set) var twoTapGuardReason: FloatingUnmuteGuardReason?

    /// Timestamp of the arming first Play when two-tap confirmation is required.
    public private(set) var unmuteArmedAtNs: UInt64?
    public private(set) var hasPendingUnmuteArmTimer: Bool = false

    /// Tracks whether capture has already been `.on` in the current session so initial startup
    /// (`.off -> .paused -> .on`) is not mistaken for a mid-session interruption.
    private var hasBeenRunningInCurrentSession: Bool = false

    /// Tracks whether the current/upcoming PiP start was initiated by the user tapping Open.
    private var pendingUserInitiatedStartNs: UInt64?
    public private(set) var currentPiPStartWasSystemInitiated: Bool = true

    public init(isSupported: Bool = true) {
        self.isSupported = isSupported
    }

    public var displayState: FloatingDisplayState {
        FloatingFrameSpec.displayState(for: confirmedInput)
    }

    public var isUnmuteArmed: Bool {
        unmuteArmedAtNs != nil && displayState == .muted
    }

    /// True when the video layer is visible to the user (foreground inline preview or active non-suspended PiP).
    /// When `false` (backgrounded with window closed or suspended), retries pause until visible again.
    public var isRenderingVisible: Bool {
        if !isAppInBackground {
            return true
        }
        return (pipLifecycle == .active || pipLifecycle == .starting) && !isSuspended
    }

    /// Maps confirmed state to AVKit's play/pause icon:
    /// - `playing` (`false`) = unmuted
    /// - `paused` (`true`) = muted (or capture off)
    public var isPlaybackPaused: Bool {
        switch confirmedInput.captureState {
        case .off:
            return true
        case .on, .paused:
            return confirmedInput.muted
        }
    }

    public var windowStatus: FloatingWindowStatus {
        guard isEnabled else { return .disabled }
        guard isSupported else { return .unsupported }
        if isSuspended && pipLifecycle == .active {
            return .suspended
        }
        switch pipLifecycle {
        case .active:
            return .open
        case .starting:
            return .starting
        case .inactive, .stopping:
            if let lastFailureMessage {
                return .failed(lastFailureMessage)
            }
            return .ready
        }
    }

    /// Exact Play eligibility matching `handlePiPSetPlaying(true, nowNs:)`.
    public func playEligibility(nowNs: UInt64) -> FloatingPlayEligibility {
        guard isEnabled, isSupported, pipLifecycle == .active else {
            return .refusedWindowClosed
        }
        guard !isSuspended else {
            return .refusedWindowSuspended
        }
        switch confirmedInput.captureState {
        case .off:
            return .refusedCaptureOff
        case .paused:
            return .refusedCapturePaused
        case .on:
            break
        }
        if isAudioInterrupted {
            return .refusedInterrupted
        }
        if let untilNs = postOpenGuardUntilNs, nowNs < untilNs {
            return .refusedPostOpenGuard
        }
        if !confirmedInput.muted {
            return .alreadyUnmuted
        }
        if requiresTwoTapUnmute {
            if let armedAt = unmuteArmedAtNs,
               nowNs >= armedAt,
               (nowNs - armedAt) <= Self.twoTapMaxIntervalNs {
                return .tapAgainToUnmute
            }
            return .needsTwoTapsToUnmute
        }
        return .unmuteInOneTap
    }

    // MARK: - Enable / Background Visibility / Confirmed Input

    public mutating func setEnabled(_ enabled: Bool, isSupported: Bool, nowNs: UInt64) -> FloatingStateEffects {
        self.isSupported = isSupported
        let wasEnabled = self.isEnabled
        self.isEnabled = enabled

        if !enabled {
            lastFailureMessage = nil
            lastRenderedFrame = nil
            pendingFrame = nil
            committedWaveformHistory = Array(repeating: 0, count: FloatingFrameSpec.waveformSampleCount)
            lastLevelFrameTimeNs = nil
            frameRetryAttempt = 0
            lastDecodeFailureTimeNs = nil
            pendingRequestedMuted = nil
            postOpenGuardUntilNs = nil
            unmuteArmedAtNs = nil
            pendingUserInitiatedStartNs = nil
            currentPiPStartWasSystemInitiated = true
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            let hadRetryTimer = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            let hadArmTimer = hasPendingUnmuteArmTimer
            hasPendingUnmuteArmTimer = false
            let hadPostOpenTimer = hasPendingPostOpenGuardTimer
            hasPendingPostOpenGuardTimer = false
            return FloatingStateEffects(
                cancelLevelTimer: hadLevelTimer,
                cancelFrameRetryTimer: hadRetryTimer,
                cancelUnmuteArmTimeoutTimer: hadArmTimer,
                cancelPostOpenGuardTimer: hadPostOpenTimer
            )
        }

        if !isSupported {
            lastFailureMessage = nil
            pendingFrame = nil
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            let hadRetryTimer = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            let hadArmTimer = hasPendingUnmuteArmTimer
            hasPendingUnmuteArmTimer = false
            let hadPostOpenTimer = hasPendingPostOpenGuardTimer
            hasPendingPostOpenGuardTimer = false
            return FloatingStateEffects(
                cancelLevelTimer: hadLevelTimer,
                cancelFrameRetryTimer: hadRetryTimer,
                cancelUnmuteArmTimeoutTimer: hadArmTimer,
                cancelPostOpenGuardTimer: hadPostOpenTimer
            )
        }

        if !wasEnabled || lastRenderedFrame == nil {
            lastFailureMessage = nil
            return forceRedraw(nowNs: nowNs)
        }

        return .none
    }

    /// Updates app background state so frame retries stop while backgrounded with the window closed
    /// and resume cleanly when visible again.
    public mutating func setAppInBackground(_ inBackground: Bool, nowNs: UInt64) -> FloatingStateEffects {
        guard isAppInBackground != inBackground else { return .none }
        isAppInBackground = inBackground

        if !isRenderingVisible {
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            let hadRetryTimer = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            if hadLevelTimer || hadRetryTimer {
                return FloatingStateEffects(
                    cancelLevelTimer: hadLevelTimer,
                    cancelFrameRetryTimer: hadRetryTimer
                )
            }
            return .none
        }

        guard isEnabled, isSupported else { return .none }
        if pendingFrame != nil || lastRenderedFrame == nil {
            return evaluateRenderForConfirmedInput(nowNs: nowNs, force: true)
        }
        return .none
    }

    /// Clears the state machine's rendered-frame cache after an external flush (e.g. explicit open recovery).
    public mutating func clearRenderedFrameCache() {
        lastRenderedFrame = nil
    }

    /// Restores a persisted outstanding two-tap requirement before Start, always unarmed.
    public mutating func restorePersistedTwoTapRequirement(_ required: Bool) -> FloatingStateEffects {
        requiresTwoTapUnmute = required
        twoTapGuardReason = nil
        let hadArmTimer = disarmUnmute()
        return FloatingStateEffects(
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            invalidatePlaybackState: true
        )
    }

    /// Applies confirmed state from the capture owner.
    /// Never called speculatively from a PiP button tap.
    public mutating func applyConfirmedInput(
        _ input: FloatingControlInput,
        nowNs: UInt64
    ) -> FloatingStateEffects {
        let previousInput = confirmedInput
        let oldPlaybackPaused = isPlaybackPaused
        confirmedInput = input
        let newPlaybackPaused = isPlaybackPaused
        let playbackChanged = (oldPlaybackPaused != newPlaybackPaused)

        var cancelArmTimer = false

        if let pending = pendingRequestedMuted, pending == input.muted {
            pendingRequestedMuted = nil
        }

        let confirmedUnmuteTransition = previousInput.muted && !input.muted

        switch input.captureState {
        case .off:
            hasBeenRunningInCurrentSession = false
            pendingRequestedMuted = nil
            cancelArmTimer = disarmUnmute() || cancelArmTimer
            if confirmedUnmuteTransition && !isAudioInterrupted {
                // Accepted deliberate unmute while stopped clears any outstanding two-tap requirement.
                requiresTwoTapUnmute = false
                twoTapGuardReason = nil
            }

        case .paused:
            cancelArmTimer = disarmUnmute() || cancelArmTimer
            if confirmedUnmuteTransition && !isAudioInterrupted && previousInput.captureState != .on {
                // Accepted deliberate unmute before capture runs clears any outstanding two-tap requirement.
                requiresTwoTapUnmute = false
                twoTapGuardReason = nil
            }
            if previousInput.captureState == .on {
                // Mid-session pause/interruption: require two-tap to unmute.
                armTwoTapRequirement(reason: .audioInterruption)
            }

        case .on:
            if previousInput.captureState == .paused && (isAudioInterrupted || hasBeenRunningInCurrentSession) {
                isAudioInterrupted = false
                cancelArmTimer = disarmUnmute() || cancelArmTimer
                armTwoTapRequirement(reason: .audioInterruption)
            }
            hasBeenRunningInCurrentSession = true

            if !input.muted {
                cancelArmTimer = disarmUnmute() || cancelArmTimer
                if confirmedUnmuteTransition && !isAudioInterrupted {
                    // Accepted deliberate unmute (two-tap or in-app/remote unmute) clears two-tap requirement.
                    requiresTwoTapUnmute = false
                    twoTapGuardReason = nil
                }
            }
        }

        guard isEnabled, isSupported else {
            return FloatingStateEffects(
                cancelUnmuteArmTimeoutTimer: cancelArmTimer,
                invalidatePlaybackState: playbackChanged
            )
        }

        var effects = evaluateRenderForConfirmedInput(nowNs: nowNs, force: false)
        if playbackChanged {
            effects.invalidatePlaybackState = true
        }
        if cancelArmTimer {
            effects.cancelUnmuteArmTimeoutTimer = true
        }
        return effects
    }

    /// Forces the current confirmed frame to be drawn immediately (e.g., on layer attach, resize, or flush).
    public mutating func forceRedraw(nowNs: UInt64) -> FloatingStateEffects {
        guard isEnabled, isSupported else {
            return .none
        }
        return evaluateRenderForConfirmedInput(nowNs: nowNs, force: true)
    }

    /// Fired when the deferred 5 Hz level/waveform throttle timer expires.
    public mutating func handleLevelThrottleTimerFired(nowNs: UInt64) -> FloatingStateEffects {
        hasPendingLevelTimer = false
        guard isEnabled, isSupported, !isSuspended, isRenderingVisible else {
            return .none
        }
        return evaluateRenderForConfirmedInput(nowNs: nowNs, force: false)
    }

    /// Fired when the 10-second two-tap arming timer expires.
    public mutating func handleUnmuteArmTimeoutFired(nowNs: UInt64) -> FloatingStateEffects {
        hasPendingUnmuteArmTimer = false
        guard let armedAt = unmuteArmedAtNs else {
            return .none
        }
        let elapsedNs = nowNs >= armedAt ? (nowNs - armedAt) : 0
        if elapsedNs <= Self.twoTapMaxIntervalNs {
            let remaining = (Self.twoTapMaxIntervalNs - elapsedNs) + Self.twoTapExpiryTimerSlackNs
            hasPendingUnmuteArmTimer = true
            return FloatingStateEffects(scheduleUnmuteArmTimeoutDelayNs: remaining)
        }
        unmuteArmedAtNs = nil
        var effects: FloatingStateEffects
        if isEnabled, isSupported {
            effects = evaluateRenderForConfirmedInput(nowNs: nowNs, force: false)
        } else {
            effects = .none
        }
        effects.invalidatePlaybackState = true
        effects.callbackAction = "arm expired (10 s)"
        return effects
    }

    /// Fired when the 1,500 ms post-open guard expires so UI eligibility updates cleanly.
    public mutating func handlePostOpenGuardExpired(nowNs: UInt64) -> FloatingStateEffects {
        hasPendingPostOpenGuardTimer = false
        guard let untilNs = postOpenGuardUntilNs else {
            return .none
        }
        if nowNs < untilNs {
            hasPendingPostOpenGuardTimer = true
            return FloatingStateEffects(schedulePostOpenGuardExpiryDelayNs: untilNs - nowNs)
        }
        postOpenGuardUntilNs = nil
        return FloatingStateEffects(invalidatePlaybackState: true)
    }

    // MARK: - Frame Enqueue Confirmation, Failure & Backpressure

    /// Commits `spec` into the rendered-frame cache ONLY AFTER `AVSampleBufferVideoRenderer.enqueue` succeeds.
    public mutating func handleFrameEnqueued(_ spec: FloatingFrameSpec, nowNs: UInt64) -> FloatingStateEffects {
        lastRenderedFrame = spec
        let hadRetryTimer = hasPendingFrameRetryTimer
        hasPendingFrameRetryTimer = false

        if let failNs = lastDecodeFailureTimeNs {
            if nowNs >= failNs && (nowNs - failNs) >= Self.decodeFailureRecoveryWindowNs {
                frameRetryAttempt = 0
                lastDecodeFailureTimeNs = nil
            }
        } else {
            frameRetryAttempt = 0
        }

        if spec.displayState == .micOn {
            committedWaveformHistory = spec.waveformHistory
            lastLevelFrameTimeNs = nowNs
        } else {
            committedWaveformHistory = Array(repeating: 0, count: FloatingFrameSpec.waveformSampleCount)
            lastLevelFrameTimeNs = nil
        }

        if pendingFrame == spec {
            pendingFrame = nil
        }

        return FloatingStateEffects(cancelFrameRetryTimer: hadRetryTimer)
    }

    /// Records that `spec` could not be enqueued due to allocation or synchronous enqueue failure.
    /// Keeps `spec` as the newest pending frame and schedules bounded backoff retry when visible.
    public mutating func handleFrameRenderFailed(
        _ spec: FloatingFrameSpec,
        clearedDisplayedImage: Bool,
        nowNs: UInt64
    ) -> FloatingStateEffects {
        recordUnsuccessfulFrame(
            spec,
            clearedDisplayedImage: clearedDisplayedImage,
            requestReadiness: false,
            action: "allocation failed (backoff retry)"
        )
    }

    /// Records an asynchronous decode/flush failure from `AVSampleBufferVideoRenderer`.
    /// Clears the rendered-frame cache, retains the latest confirmed spec, preserves bounded retry backoff
    /// across repeated async failures, and stops retries while backgrounded with the window closed.
    public mutating func handleAsynchronousDecodeFailure(nowNs: UInt64) -> FloatingStateEffects {
        lastRenderedFrame = nil
        lastDecodeFailureTimeNs = nowNs
        if displayState != .micOn {
            committedWaveformHistory = Array(repeating: 0, count: FloatingFrameSpec.waveformSampleCount)
            lastLevelFrameTimeNs = nil
        }
        let latestSpec = buildTargetFrameSpec(force: true)
        return recordUnsuccessfulFrame(
            latestSpec,
            clearedDisplayedImage: true,
            requestReadiness: false,
            action: isRenderingVisible
                ? "decode failed (backoff retry)"
                : "decode failed (paused while hidden)"
        )
    }

    /// Records that the renderer was not ready for more media data.
    /// Avoids allocating a buffer, retains only the newest pending spec, requests readiness notification,
    /// and schedules a bounded fallback retry when visible.
    public mutating func handleFrameRenderDeferredNotReady(
        _ spec: FloatingFrameSpec,
        clearedDisplayedImage: Bool,
        nowNs: UInt64
    ) -> FloatingStateEffects {
        recordUnsuccessfulFrame(
            spec,
            clearedDisplayedImage: clearedDisplayedImage,
            requestReadiness: true,
            action: "not ready (pending retry)"
        )
    }

    /// Retries rendering the latest confirmed state when renderer readiness or retry backoff triggers.
    public mutating func handleFrameRetryDue(nowNs: UInt64) -> FloatingStateEffects {
        hasPendingFrameRetryTimer = false
        guard isEnabled, isSupported else {
            pendingFrame = nil
            return .none
        }
        guard isRenderingVisible else {
            // Do not retry while backgrounded with the window closed/suspended; keep pendingFrame.
            return .none
        }
        guard pendingFrame != nil || lastRenderedFrame == nil else {
            return .none
        }
        let forceState = (lastRenderedFrame == nil)
            || (lastRenderedFrame?.displayState != displayState)
            || (lastRenderedFrame?.showTapAgainToUnmute != isUnmuteArmed)
        return evaluateRenderForConfirmedInput(nowNs: nowNs, force: forceState)
    }

    private mutating func recordUnsuccessfulFrame(
        _ spec: FloatingFrameSpec,
        clearedDisplayedImage: Bool,
        requestReadiness: Bool,
        action: String
    ) -> FloatingStateEffects {
        if clearedDisplayedImage {
            lastRenderedFrame = nil
            if spec.displayState != .micOn {
                committedWaveformHistory = Array(repeating: 0, count: FloatingFrameSpec.waveformSampleCount)
                lastLevelFrameTimeNs = nil
            }
        }
        pendingFrame = spec

        guard isEnabled, isSupported else {
            let hadRetry = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            return FloatingStateEffects(cancelFrameRetryTimer: hadRetry, callbackAction: action)
        }

        // Stop unnecessary retries while backgrounded with the window closed/suspended.
        guard isRenderingVisible else {
            let hadRetry = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            return FloatingStateEffects(cancelFrameRetryTimer: hadRetry, callbackAction: action)
        }

        let scheduleIndex = min(frameRetryAttempt, Self.frameRetryBackoffScheduleNs.count - 1)
        let delayNs = Self.frameRetryBackoffScheduleNs[scheduleIndex]
        frameRetryAttempt = min(frameRetryAttempt + 1, Self.frameRetryBackoffScheduleNs.count)
        hasPendingFrameRetryTimer = true

        return FloatingStateEffects(
            scheduleFrameRetryDelayNs: delayNs,
            requestMediaDataWhenReady: requestReadiness,
            callbackAction: action
        )
    }

    // MARK: - System Events & External Mute

    /// Disarms any active two-tap unmute prompt when an explicit external mute (e.g. app Mute button) occurs.
    public mutating func handleExternalMute(nowNs: UInt64) -> FloatingStateEffects {
        pendingRequestedMuted = true
        let wasArmed = isUnmuteArmed
        let hadArmTimer = disarmUnmute()
        var effects = FloatingStateEffects(
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            invalidatePlaybackState: wasArmed
        )
        if wasArmed {
            mergeDisarmRedrawIfNeeded(into: &effects, nowNs: nowNs)
        }
        return effects
    }

    /// Marks an upcoming PiP start as initiated explicitly by the user tapping Open Floating Window.
    public mutating func noteUserInitiatedPiPStart(nowNs: UInt64) {
        pendingUserInitiatedStartNs = nowNs
    }

    public mutating func handleAudioInterruptionBegan(nowNs: UInt64) -> FloatingStateEffects {
        isAudioInterrupted = true
        let hadArmTimer = disarmUnmute()
        armTwoTapRequirement(reason: .audioInterruption)

        var effects = FloatingStateEffects(
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            invalidatePlaybackState: true,
            callbackAction: "interruption began (two-tap required)"
        )
        mergeDisarmRedrawIfNeeded(into: &effects, nowNs: nowNs)
        return effects
    }

    public mutating func handleAudioInterruptionEnded(nowNs: UInt64) -> FloatingStateEffects {
        isAudioInterrupted = false
        let hadArmTimer = disarmUnmute()
        armTwoTapRequirement(reason: .audioInterruption)

        var effects = FloatingStateEffects(
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            invalidatePlaybackState: true,
            callbackAction: "interruption ended (two-tap required)"
        )
        mergeDisarmRedrawIfNeeded(into: &effects, nowNs: nowNs)
        return effects
    }

    public mutating func handleMediaServicesReset(nowNs: UInt64) -> FloatingStateEffects {
        isAudioInterrupted = false
        let hadArmTimer = disarmUnmute()
        armTwoTapRequirement(reason: .mediaServicesReset)

        var effects = FloatingStateEffects(
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            invalidatePlaybackState: true,
            callbackAction: "media reset (two-tap required)"
        )
        mergeDisarmRedrawIfNeeded(into: &effects, nowNs: nowNs)
        return effects
    }

    // MARK: - PiP Lifecycle Events

    public mutating func handlePiPWillStart(nowNs: UInt64) -> FloatingStateEffects {
        lastFailureMessage = nil
        pipLifecycle = .starting
        if let pendingNs = pendingUserInitiatedStartNs,
           nowNs >= pendingNs,
           (nowNs - pendingNs) <= Self.userInitiatedStartWindowNs {
            currentPiPStartWasSystemInitiated = false
        } else {
            currentPiPStartWasSystemInitiated = true
        }
        pendingUserInitiatedStartNs = nil

        var effects = FloatingStateEffects(
            invalidatePlaybackState: true,
            callbackAction: "starting"
        )
        if isEnabled, isSupported, (lastRenderedFrame == nil || pendingFrame != nil) {
            let redraw = evaluateRenderForConfirmedInput(nowNs: nowNs, force: true)
            effects.renderFrame = redraw.renderFrame
            effects.cancelLevelTimer = redraw.cancelLevelTimer
            effects.cancelFrameRetryTimer = redraw.cancelFrameRetryTimer
        }
        return effects
    }

    public mutating func handlePiPDidStart(nowNs: UInt64) -> FloatingStateEffects {
        lastFailureMessage = nil
        pipLifecycle = .active

        // (b): Refuse Play for 1,500 ms after EVERY window open (user OR system).
        let (candidate, overflow) = nowNs.addingReportingOverflow(Self.postOpenUnmuteGuardNs)
        postOpenGuardUntilNs = overflow ? UInt64.max : candidate
        hasPendingPostOpenGuardTimer = true

        return FloatingStateEffects(
            schedulePostOpenGuardExpiryDelayNs: Self.postOpenUnmuteGuardNs,
            invalidatePlaybackState: true,
            callbackAction: "open (guard \(Self.postOpenUnmuteGuardNs / 1_000_000) ms)"
        )
    }

    public mutating func handlePiPFailedToStart(errorDescription: String) -> FloatingStateEffects {
        pipLifecycle = .inactive
        isSuspended = false
        lastFailureMessage = errorDescription
        pendingUserInitiatedStartNs = nil
        currentPiPStartWasSystemInitiated = true
        postOpenGuardUntilNs = nil
        let hadArmTimer = disarmUnmute()
        let hadPostOpenTimer = hasPendingPostOpenGuardTimer
        hasPendingPostOpenGuardTimer = false
        let hadRetryTimer = !isRenderingVisible && hasPendingFrameRetryTimer
        if hadRetryTimer {
            hasPendingFrameRetryTimer = false
        }
        return FloatingStateEffects(
            cancelFrameRetryTimer: hadRetryTimer,
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            cancelPostOpenGuardTimer: hadPostOpenTimer,
            invalidatePlaybackState: true,
            callbackAction: "failed"
        )
    }

    /// Closing or restoring the window never stops capture and never unmutes by itself.
    /// If AVKit sent a Pause before stopping (Close `X`), the microphone stays muted.
    public mutating func handlePiPWillStop(nowNs: UInt64) -> FloatingStateEffects {
        pipLifecycle = .stopping
        postOpenGuardUntilNs = nil
        let hadArmTimer = disarmUnmute()
        let hadPostOpenTimer = hasPendingPostOpenGuardTimer
        hasPendingPostOpenGuardTimer = false

        return FloatingStateEffects(
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            cancelPostOpenGuardTimer: hadPostOpenTimer,
            callbackAction: "closing"
        )
    }

    public mutating func handlePiPDidStop() -> FloatingStateEffects {
        pipLifecycle = .inactive
        isSuspended = false
        pendingUserInitiatedStartNs = nil
        currentPiPStartWasSystemInitiated = true
        postOpenGuardUntilNs = nil
        let hadArmTimer = disarmUnmute()
        let hadPostOpenTimer = hasPendingPostOpenGuardTimer
        hasPendingPostOpenGuardTimer = false
        let hadLevelTimer = hasPendingLevelTimer
        hasPendingLevelTimer = false
        let hadRetryTimer = !isRenderingVisible && hasPendingFrameRetryTimer
        if hadRetryTimer {
            hasPendingFrameRetryTimer = false
        }
        return FloatingStateEffects(
            cancelLevelTimer: hadLevelTimer,
            cancelFrameRetryTimer: hadRetryTimer,
            cancelUnmuteArmTimeoutTimer: hadArmTimer,
            cancelPostOpenGuardTimer: hadPostOpenTimer,
            invalidatePlaybackState: true,
            callbackAction: "closed"
        )
    }

    public mutating func handlePiPSuspendedChanged(_ suspended: Bool, nowNs: UInt64) -> FloatingStateEffects {
        // Ignore stale post-stop suspension KVO notifications.
        if suspended && (pipLifecycle == .inactive || pipLifecycle == .stopping) {
            return .none
        }

        let wasSuspended = isSuspended
        isSuspended = suspended
        if suspended {
            // (a): Suspension requires two-tap to unmute and takes any arming back.
            let hadArmTimer = disarmUnmute()
            armTwoTapRequirement(reason: .pipSuspension)
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            let hadRetryTimer = !isRenderingVisible && hasPendingFrameRetryTimer
            if hadRetryTimer {
                hasPendingFrameRetryTimer = false
            }
            return FloatingStateEffects(
                cancelLevelTimer: hadLevelTimer,
                cancelFrameRetryTimer: hadRetryTimer,
                cancelUnmuteArmTimeoutTimer: hadArmTimer,
                invalidatePlaybackState: true,
                callbackAction: "suspended"
            )
        }
        if wasSuspended && !suspended {
            // (a): Unsuspension keeps two-tap required and takes any arming back.
            let hadArmTimer = disarmUnmute()
            armTwoTapRequirement(reason: .pipSuspension)
            // Clear level throttle timestamp so an immediate live-level refresh on resumption
            // draws without waiting for the 200 ms level throttle window.
            lastLevelFrameTimeNs = nil
            var effects = FloatingStateEffects(
                cancelUnmuteArmTimeoutTimer: hadArmTimer,
                invalidatePlaybackState: true,
                callbackAction: "resumed (two-tap required)"
            )
            if isEnabled, isSupported {
                let redraw = evaluateRenderForConfirmedInput(nowNs: nowNs, force: true)
                effects.renderFrame = redraw.renderFrame
                effects.cancelLevelTimer = redraw.cancelLevelTimer
                effects.cancelFrameRetryTimer = redraw.cancelFrameRetryTimer
            }
            return effects
        }
        return .none
    }

    // MARK: - PiP Play/Pause Request (`playing == unmuted`, `paused == muted`)

    /// Handles `AVPictureInPictureSampleBufferPlaybackDelegate.pictureInPictureController(_:setPlaying:)`.
    ///
    /// - `setPlaying(false)` (Pause -> Mute):
    ///   Always works immediately in EVERY state, forwarding `requestMuted = true` / `.pause`
    ///   even if already muted (so the runner advances `muteOrder`). Nothing ever unmutes on Close.
    ///
    /// - `setPlaying(true)` (Play -> Unmute):
    ///   Refused unless PiP is `.active`, not suspended, capture is `.on`, not audio-interrupted,
    ///   and outside the 1,500 ms post-open guard (Rule b).
    ///   When Rule (a) applies (after interruption, media reset, or window suspension):
    ///   first Play only arms (`MUTED` + `TAP AGAIN TO UNMUTE`); second Play in `[300 ms, 10 s]` unmutes;
    ///   after 10 s it starts over from the beginning.
    ///   When permitted and already unmuted without an active two-tap guard, forwards `requestMuted = false`
    ///   so explicit local actions pass through unchanged.
    ///
    /// `confirmedInput` is NEVER mutated here; display changes only when confirmed via `applyConfirmedInput`.
    public mutating func handlePiPSetPlaying(_ playing: Bool, nowNs: UInt64) -> FloatingStateEffects {
        if !playing {
            // Every pause from the floating window mutes immediately in every state.
            let wasArmed = isUnmuteArmed
            let hadArmTimer = disarmUnmute()
            let alreadyMuted = confirmedInput.muted
            pendingRequestedMuted = true

            var effects = FloatingStateEffects(
                cancelUnmuteArmTimeoutTimer: hadArmTimer,
                requestMuted: true,
                muteAction: .pause,
                invalidatePlaybackState: true,
                callbackAction: alreadyMuted ? "muted (confirmed)" : "muted"
            )
            if wasArmed && isEnabled && isSupported {
                mergeDisarmRedrawIfNeeded(into: &effects, nowNs: nowNs)
            }
            return effects
        }

        // Play (`setPlaying(true)`)
        guard isEnabled, isSupported, pipLifecycle == .active else {
            return FloatingStateEffects(
                invalidatePlaybackState: true,
                callbackAction: "refused (not active)"
            )
        }

        guard !isSuspended else {
            return FloatingStateEffects(
                invalidatePlaybackState: true,
                callbackAction: "refused (suspended)"
            )
        }

        switch confirmedInput.captureState {
        case .off:
            return FloatingStateEffects(
                invalidatePlaybackState: true,
                callbackAction: "refused (capture off)"
            )
        case .paused:
            return FloatingStateEffects(
                invalidatePlaybackState: true,
                callbackAction: "refused (capture paused)"
            )
        case .on:
            break
        }

        if isAudioInterrupted {
            return FloatingStateEffects(
                invalidatePlaybackState: true,
                callbackAction: "refused (interrupted)"
            )
        }

        // (b): Play is refused for 1,500 ms after the window opened (user or system).
        if let untilNs = postOpenGuardUntilNs, nowNs < untilNs {
            return FloatingStateEffects(
                invalidatePlaybackState: true,
                callbackAction: "refused (post-open guard 1500 ms)"
            )
        }

        if !confirmedInput.muted {
            if requiresTwoTapUnmute {
                return FloatingStateEffects(
                    invalidatePlaybackState: true,
                    callbackAction: "refused (guarded while unmuted)"
                )
            }
            // Pass on permitted explicit local action even when unchanged.
            pendingRequestedMuted = false
            return FloatingStateEffects(
                requestMuted: false,
                muteAction: .play(twoTapConfirmed: false),
                invalidatePlaybackState: true,
                callbackAction: "unmuted (confirmed)"
            )
        }

        // Confirmed muted: check Rule (a) two-tap requirement.
        if requiresTwoTapUnmute {
            if let armedAt = unmuteArmedAtNs {
                let elapsedNs = nowNs >= armedAt ? (nowNs - armedAt) : 0
                if elapsedNs < Self.twoTapMinIntervalNs {
                    return FloatingStateEffects(
                        invalidatePlaybackState: true,
                        callbackAction: "refused (second tap under 300 ms)"
                    )
                }
                if elapsedNs <= Self.twoTapMaxIntervalNs {
                    let hadArmTimer = disarmUnmute()
                    pendingRequestedMuted = false
                    var effects = FloatingStateEffects(
                        cancelUnmuteArmTimeoutTimer: hadArmTimer,
                        requestMuted: false,
                        muteAction: .play(twoTapConfirmed: true),
                        invalidatePlaybackState: true,
                        callbackAction: "unmuted (second tap)"
                    )
                    mergeDisarmRedrawIfNeeded(into: &effects, nowNs: nowNs)
                    return effects
                }
                // After 10 seconds, start again from the beginning.
                return armFirstPlayTap(nowNs: nowNs, restartedAfterExpiry: true)
            }
            return armFirstPlayTap(nowNs: nowNs, restartedAfterExpiry: false)
        }

        // Neither (a) nor (b) blocks: one Play is enough.
        pendingRequestedMuted = false
        return FloatingStateEffects(
            requestMuted: false,
            muteAction: .play(twoTapConfirmed: false),
            invalidatePlaybackState: true,
            callbackAction: "unmuted"
        )
    }

    // MARK: - Helpers

    private mutating func armTwoTapRequirement(reason: FloatingUnmuteGuardReason) {
        requiresTwoTapUnmute = true
        twoTapGuardReason = reason
    }

    @discardableResult
    private mutating func disarmUnmute() -> Bool {
        unmuteArmedAtNs = nil
        let hadTimer = hasPendingUnmuteArmTimer
        hasPendingUnmuteArmTimer = false
        return hadTimer
    }

    private mutating func armFirstPlayTap(nowNs: UInt64, restartedAfterExpiry: Bool) -> FloatingStateEffects {
        unmuteArmedAtNs = nowNs
        hasPendingUnmuteArmTimer = true
        var effects = evaluateRenderForConfirmedInput(nowNs: nowNs, force: true)
        effects.scheduleUnmuteArmTimeoutDelayNs = Self.twoTapMaxIntervalNs + Self.twoTapExpiryTimerSlackNs
        effects.invalidatePlaybackState = true
        effects.callbackAction = restartedAfterExpiry
            ? "armed (restarted after 10 s)"
            : "armed (tap again to unmute)"
        return effects
    }

    private mutating func mergeDisarmRedrawIfNeeded(into effects: inout FloatingStateEffects, nowNs: UInt64) {
        guard isEnabled, isSupported else { return }
        if lastRenderedFrame?.showTapAgainToUnmute == true || pendingFrame?.showTapAgainToUnmute == true {
            let redraw = evaluateRenderForConfirmedInput(nowNs: nowNs, force: false)
            effects.renderFrame = redraw.renderFrame
            if redraw.cancelLevelTimer { effects.cancelLevelTimer = true }
            if redraw.cancelFrameRetryTimer { effects.cancelFrameRetryTimer = true }
        }
    }

    private func buildTargetFrameSpec(force: Bool) -> FloatingFrameSpec {
        let state = displayState
        guard state == .micOn else {
            return FloatingFrameSpec(
                displayState: state,
                levelSegments: 0,
                waveformHistory: [],
                showTapAgainToUnmute: isUnmuteArmed
            )
        }
        let segments = FloatingFrameSpec.quantizedLevelSegments(for: confirmedInput.inputLevel)
        let enteringMicOn = (lastRenderedFrame?.displayState != .micOn)
        let nextHistory: [UInt8]
        if enteringMicOn {
            nextHistory = FloatingFrameSpec.normalizeWaveformHistory([], latestLevel: segments)
        } else if force {
            var copy = committedWaveformHistory
            if copy.count != FloatingFrameSpec.waveformSampleCount {
                copy = FloatingFrameSpec.normalizeWaveformHistory(copy, latestLevel: segments)
            } else {
                copy[copy.count - 1] = UInt8(segments)
            }
            nextHistory = copy
        } else {
            var shifted = committedWaveformHistory
            if shifted.count != FloatingFrameSpec.waveformSampleCount {
                shifted = FloatingFrameSpec.normalizeWaveformHistory(shifted, latestLevel: segments)
            } else {
                shifted.removeFirst()
                shifted.append(UInt8(segments))
            }
            nextHistory = shifted
        }
        return FloatingFrameSpec(
            displayState: .micOn,
            levelSegments: segments,
            waveformHistory: nextHistory,
            showTapAgainToUnmute: false
        )
    }

    private mutating func evaluateRenderForConfirmedInput(nowNs: UInt64, force: Bool) -> FloatingStateEffects {
        let target = buildTargetFrameSpec(force: force)

        // Never draw or schedule retries while backgrounded with the window closed/suspended.
        guard isRenderingVisible else {
            pendingFrame = target
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            let hadRetryTimer = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            if hadLevelTimer || hadRetryTimer {
                return FloatingStateEffects(
                    cancelLevelTimer: hadLevelTimer,
                    cancelFrameRetryTimer: hadRetryTimer
                )
            }
            return .none
        }

        if !force, let last = lastRenderedFrame, target == last {
            pendingFrame = nil
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            let hadRetryTimer = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            if hadLevelTimer || hadRetryTimer {
                return FloatingStateEffects(
                    cancelLevelTimer: hadLevelTimer,
                    cancelFrameRetryTimer: hadRetryTimer
                )
            }
            return .none
        }

        let isStateOrPromptChange = force
            || (lastRenderedFrame == nil)
            || (lastRenderedFrame?.displayState != target.displayState)
            || (lastRenderedFrame?.showTapAgainToUnmute != target.showTapAgainToUnmute)
        if isStateOrPromptChange {
            // While recovering from an async decode failure with a backoff timer already armed,
            // retain the newest confirmed spec without bypassing retry backoff (unless forced by retry/open).
            if !force && lastDecodeFailureTimeNs != nil && hasPendingFrameRetryTimer {
                pendingFrame = target
                return .none
            }
            pendingFrame = target
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            let hadRetryTimer = hasPendingFrameRetryTimer
            hasPendingFrameRetryTimer = false
            return FloatingStateEffects(
                renderFrame: target,
                cancelLevelTimer: hadLevelTimer,
                cancelFrameRetryTimer: hadRetryTimer
            )
        }

        // Do not draw level/waveform-only frames while PiP is suspended.
        if isSuspended {
            pendingFrame = target
            let hadLevelTimer = hasPendingLevelTimer
            hasPendingLevelTimer = false
            return hadLevelTimer ? FloatingStateEffects(cancelLevelTimer: true) : .none
        }

        // Level/waveform-only change within `.micOn`: enforce >= 200 ms spacing (at most 5 Hz).
        if let lastTime = lastLevelFrameTimeNs,
           nowNs >= lastTime,
           (nowNs - lastTime) < Self.levelUpdateMinIntervalNs {
            pendingFrame = target
            let remaining = Self.levelUpdateMinIntervalNs - (nowNs - lastTime)
            if !hasPendingLevelTimer {
                hasPendingLevelTimer = true
                return FloatingStateEffects(scheduleLevelTimerDelayNs: remaining)
            }
            return .none
        }

        pendingFrame = target
        let hadLevelTimer = hasPendingLevelTimer
        hasPendingLevelTimer = false
        let hadRetryTimer = hasPendingFrameRetryTimer
        hasPendingFrameRetryTimer = false
        return FloatingStateEffects(
            renderFrame: target,
            cancelLevelTimer: hadLevelTimer,
            cancelFrameRetryTimer: hadRetryTimer
        )
    }
}
