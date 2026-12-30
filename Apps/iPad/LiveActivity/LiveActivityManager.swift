// SPDX-License-Identifier: MIT
import Foundation
import MicLinkCore

/// Owns the single SkyMic Live Activity lifecycle in the host app:
/// - Ends any leftover activities from a prior app process on launch with neutral final content.
/// - Starts one Live Activity when capture starts (in the foreground) and ensures never more than one.
/// - Ends the Live Activity immediately when capture stops or halts, retaining epoch-scoped bounded
///   background execution assertions across `endActivity(...)` completion (and replacement teardown
///   for coalesced Stop/Start).
/// - Invalidates queued starts/renewals on every transition to stopped and rechecks foreground,
///   epoch, wanted, and captureStarted immediately before calling `requestActivity`.
/// - Replaces the Live Activity rarely: only after a real return from the background AND when it is
///   older than 4 hours, has used more than 100 updates, or was ended by the system.
/// - Owns the intent `sessionID` at capture-epoch scope so it stays stable across activity
///   replacements within the same epoch and rotates/invalidates on stop or epoch change.
/// - Publishes a bounded freshness deadline (`staleDate`, default 15 min) with periodic renewal
///   (default 12 min).
/// - Caps cumulative waveform updates (including silence flattening and switch to elapsed timer) to
///   at most 120 per activity with zero refill (so waves + 12-min renewals <= 160 over 8 hours),
///   and switches to the elapsed timer within the budget whenever either the 120-wave cap or the
///   200-update total budget runs out so the waveform never freezes.
///   Counts every submitted update; from 200 used updates onward, sends only control changes
///   (muted / live / stopped, `muteOrder`, Unmute eligibility, `showFloatingWindowButton`) and
///   freshness renewals, holding other text changes until the next such change or renewal.
/// - Uses one identity- and generation-tagged update worker per activity generation so a cancelled
///   worker can never consume pending updates or clear a replacement worker.
/// - Remembers user dismissal for the current capture epoch and clears it only on a genuine
///   foreground return from background or a new capture epoch (never on temporary inactivity).
/// - Validates every Live Activity button intent against the capture epoch's `sessionID` and, for
///   Unmute, forwards the state's `muteOrder` so `SenderEffectRunner` verifies both epoch and
///   `muteOrder` on its queue directly before unmuting. A Mute never needs a `muteOrder`.
@MainActor
public final class LiveActivityManager {
    /// Apple ActivityKit hard limit for an active Live Activity (8 hours).
    public static let systemMaxActivityDurationSeconds: TimeInterval = 8 * 60 * 60
    /// Replace on real return from background if the current activity is older than 4 hours.
    public static let defaultReplacementAgeThresholdSeconds: TimeInterval = 4 * 60 * 60
    /// Replace on real return from background if the current activity has used more than 100 updates.
    public static let defaultReplacementUpdateCountThreshold: Int = 100
    /// Bounded freshness deadline (`staleDate`) carried by active content so a background crash
    /// degrades promptly to the unavailable state instead of lingering for up to 8 hours.
    public static let defaultFreshnessLeaseSeconds: TimeInterval = 15 * 60
    /// Periodic freshness renewal interval while alive (at most 39 renewals over 8 hours;
    /// combined with 120 max waves: 120 + 39 = 159 <= 160).
    public static let defaultFreshnessRenewalIntervalSeconds: TimeInterval = 12 * 60
    /// Steady 1 Hz waveform sampling interval (1000 ms).
    public static let defaultWaveformUpdateIntervalMs: UInt64 = 1_000
    /// Hard lifetime cap on waveform-driven updates (every wave update, every silence flattening,
    /// and the final switch to elapsed timer) per Live Activity instance. Zero refill over time;
    /// reset ONLY when a replacement activity is successfully created.
    public static let defaultMaxWaveformUpdatesPerActivity: Int = 120
    /// From this many submitted updates on an activity onward, only control changes (muted / live /
    /// stopped, `muteOrder`, Unmute eligibility, `showFloatingWindowButton`) and periodic freshness
    /// renewals are sent; all other text changes wait for the next such change or renewal
    /// . Reaching this budget before the waveform cap also switches to the elapsed timer
    /// within the budget so the waveform never freezes.
    public static let defaultReserveOnlyUpdateThreshold: Int = 200

    public struct Metrics: Equatable, Sendable {
        public var startCount: Int = 0
        public var renewCount: Int = 0
        public var endCount: Int = 0
        public var leftoverEndCount: Int = 0
        public var updateAttemptCount: Int = 0
        public var updateCompletedCount: Int = 0
        public var updateSkippedUnchangedCount: Int = 0
        public var updateDeferredByReserveCount: Int = 0
        public var waveformUpdateCountTotal: Int = 0
        public var waveformBudgetExhaustedCount: Int = 0
        public var freshnessRenewalCount: Int = 0
        public var intentAcceptedCount: Int = 0
        public var intentRejectedCount: Int = 0
        public var lastStartErrorDescription: String?
    }

    private struct PendingUpdate {
        let state: MicLinkActivityAttributes.ContentState
        let staleDate: Date?
        let generation: UInt64
    }

    private struct UpdateWorker {
        let id: UUID
        let generation: UInt64
        let task: Task<Void, Never>
    }

    private let driver: any LiveActivityDriving
    private let nowDate: () -> Date
    private let newSessionID: () -> UUID
    private let replacementAgeThresholdSeconds: TimeInterval
    private let replacementUpdateCountThreshold: Int
    private let freshnessLeaseSeconds: TimeInterval
    private let freshnessRenewalIntervalSeconds: TimeInterval
    private let maxWaveformUpdatesPerActivity: Int
    private let reserveOnlyUpdateThreshold: Int
    private let backgroundStopCoordinator: BackgroundStopAssertionCoordinator?
    private let onRequestSetMuted: (_ expectedEpoch: UInt64, _ desiredMuted: Bool, _ expectedMuteOrder: UInt64?) -> Void
    private let onRequestOpenFloatingWindow: (_ expectedEpoch: UInt64) -> Void
    private let levelDBFSProvider: () -> Float?

    /// Active ActivityKit instance ID (cleared while ending/replacing or when system ended).
    public private(set) var currentActivityID: String?
    /// Capture-epoch-scoped identifier carried by buttons; preserved across activity replacements
    /// within the same capture epoch and cleared/rotated only on stop or epoch change.
    public private(set) var currentSessionID: UUID?
    /// Active capture epoch owning `currentSessionID` and `sessionStartedAt`.
    public private(set) var currentEpoch: UInt64?
    /// Creation time of the current ActivityKit instance (used for > 4h replacement check).
    public private(set) var currentActivityStartedAt: Date?
    public private(set) var currentStaleDate: Date?
    public private(set) var lastActivityUpdateSentAt: Date?
    public private(set) var sessionStartedAt: Date?
    /// Last state committed to the ActivityKit delivery pipeline.
    public private(set) var lastPushedState: MicLinkActivityAttributes.ContentState?
    /// Latest desired state from snapshots (may include text changes deferred past 200 updates).
    public private(set) var latestDesiredState: MicLinkActivityAttributes.ContentState?
    public private(set) var isAppForeground: Bool = false
    /// Cumulative waveform updates consumed by the current activity (`<= maxWaveformUpdatesPerActivity`).
    public private(set) var activityWaveformUpdateCount: Int = 0
    /// Total `driver.updateActivity` submissions on the current activity (waves + renewals + states).
    public private(set) var activityUpdateCount: Int = 0
    /// True once either `activityWaveformUpdateCount` reaches `maxWaveformUpdatesPerActivity`
    /// or total used updates reach `reserveOnlyUpdateThreshold`.
    public var waveformBudgetExhausted: Bool {
        activityWaveformUpdateCount >= maxWaveformUpdatesPerActivity
            || projectedUsedUpdates >= reserveOnlyUpdateThreshold
    }
    /// Capture epoch for which the user dismissed the Live Activity (suppresses automatic recreation
    /// until the next explicit Start or genuine return from background).
    public private(set) var dismissedEpoch: UInt64?
    /// Capture epoch for which the system ended the Live Activity (e.g. 8-hour ceiling).
    /// Suppresses same-epoch recreation until a genuine return from background or a new capture
    /// epoch.
    public private(set) var systemEndedEpoch: UInt64?
    public private(set) var metrics = Metrics()

    public var waveformUpdateIntervalMs: UInt64 {
        didSet {
            let clamped = max(50, min(5_000, waveformUpdateIntervalMs))
            if clamped != waveformUpdateIntervalMs {
                waveformUpdateIntervalMs = clamped
                return
            }
            if waveformTimer != nil {
                restartWaveformTimer()
            }
        }
    }

    // Confirmed state from the most recent `SenderRunnerSnapshot`.
    private var lastSnapshotEpoch: UInt64 = 0
    private var lastSnapshotWanted: Bool = false
    private var lastSnapshotCaptureStarted: Bool = false
    private var lastSnapshotCapture: CaptureState = .off
    private var lastSnapshotIsAudioInterrupted: Bool = false
    private var lastSnapshotConfirmedMuted: Bool = false
    private var lastSnapshotMuteOrder: UInt64 = 0
    private var lastSnapshotShowFloatingWindowButton: Bool = false
    private var lastSnapshotModel: iPadSenderModel?
    private var levelBars: [UInt8] = MicLinkActivityAttributes.ContentState.flatBars

    private var hasEnteredBackground: Bool = false
    private var hasRecordedWaveformBudgetExhausted: Bool = false
    private var lifecycleGeneration: UInt64 = 0
    private var cancelStateObservation: (@MainActor () -> Void)?
    private var waveformTimer: DispatchSourceTimer?
    private var freshnessTimer: DispatchSourceTimer?
    private var lifecycleChain: Task<Void, Never>?
    private var activeUpdateWorker: UpdateWorker?
    private var pendingUpdate: PendingUpdate?
    private var isShutDown: Bool = false

    #if DEBUG
    /// Optional DEBUG-only preview override for deterministic simulator screenshots without a live Mac peer.
    public private(set) var debugPreviewOverrideActive: Bool = false
    #endif

    public init(
        driver: any LiveActivityDriving,
        nowDate: @escaping () -> Date = Date.init,
        newSessionID: @escaping () -> UUID = UUID.init,
        replacementAgeThresholdSeconds: TimeInterval = LiveActivityManager.defaultReplacementAgeThresholdSeconds,
        replacementUpdateCountThreshold: Int = LiveActivityManager.defaultReplacementUpdateCountThreshold,
        freshnessLeaseSeconds: TimeInterval = LiveActivityManager.defaultFreshnessLeaseSeconds,
        freshnessRenewalIntervalSeconds: TimeInterval = LiveActivityManager.defaultFreshnessRenewalIntervalSeconds,
        waveformUpdateIntervalMs: UInt64 = LiveActivityManager.defaultWaveformUpdateIntervalMs,
        maxWaveformUpdatesPerActivity: Int = LiveActivityManager.defaultMaxWaveformUpdatesPerActivity,
        reserveOnlyUpdateThreshold: Int = LiveActivityManager.defaultReserveOnlyUpdateThreshold,
        backgroundStopCoordinator: BackgroundStopAssertionCoordinator? = nil,
        levelDBFSProvider: @escaping () -> Float? = { nil },
        onRequestSetMuted: @escaping (_ expectedEpoch: UInt64, _ desiredMuted: Bool, _ expectedMuteOrder: UInt64?) -> Void,
        onRequestOpenFloatingWindow: @escaping (_ expectedEpoch: UInt64) -> Void
    ) {
        self.driver = driver
        self.nowDate = nowDate
        self.newSessionID = newSessionID
        self.replacementAgeThresholdSeconds = max(0, replacementAgeThresholdSeconds)
        self.replacementUpdateCountThreshold = max(0, replacementUpdateCountThreshold)
        self.freshnessLeaseSeconds = max(10, freshnessLeaseSeconds)
        self.freshnessRenewalIntervalSeconds = max(5, min(freshnessRenewalIntervalSeconds, max(5, freshnessLeaseSeconds - 1)))
        self.waveformUpdateIntervalMs = max(50, min(5_000, waveformUpdateIntervalMs))
        self.maxWaveformUpdatesPerActivity = max(0, maxWaveformUpdatesPerActivity)
        self.reserveOnlyUpdateThreshold = max(0, reserveOnlyUpdateThreshold)
        self.backgroundStopCoordinator = backgroundStopCoordinator
        self.levelDBFSProvider = levelDBFSProvider
        self.onRequestSetMuted = onRequestSetMuted
        self.onRequestOpenFloatingWindow = onRequestOpenFloatingWindow
    }

    deinit {
        waveformTimer?.cancel()
        waveformTimer = nil
        freshnessTimer?.cancel()
        freshnessTimer = nil
    }

    // MARK: - State Mapping

    public static func makeContentState(
        from model: iPadSenderModel,
        confirmedCaptureMuted: Bool,
        muteOrder: UInt64 = 0,
        showFloatingWindowButton: Bool = false,
        levelBars: [UInt8],
        useElapsedTimer: Bool = false,
        sessionStartedAt: Date = Date(timeIntervalSince1970: 0)
    ) -> MicLinkActivityAttributes.ContentState {
        let isPaused = model.isCaptureKnownPause || model.isAudioInterrupted
        let isUnmuteBlockedWhileRunning = confirmedCaptureMuted && !iPadSenderModel.canUnmuteWhileRunning(
            wanted: model.wanted,
            captureStarted: model.captureStarted,
            capture: model.capture,
            isAudioInterrupted: model.isAudioInterrupted,
            muted: confirmedCaptureMuted,
            confirmedCaptureMuted: confirmedCaptureMuted
        )
        let isActuallySending = model.isSending && !confirmedCaptureMuted && !isPaused

        // Priority order:
        // 1. Muted is always visible as muted (also while recovering, connecting, waiting, or paused).
        // 2. Paused (capture known pause, not muted), no waves.
        // 3. Live (red dot + Live) ONLY while sound is really sent to the Mac.
        // 4. Waiting (not sending beats live: connecting, verifying, recovering, checking route,
        //    waiting for Mac audio report, Mac output unavailable) — amber, distinct symbol, no waves.
        let micState: MicLinkActivityAttributes.ContentState.MicVisualState
        if confirmedCaptureMuted {
            micState = .muted
        } else if isPaused {
            micState = .paused
        } else if isActuallySending {
            micState = .live
        } else {
            micState = .waiting
        }

        let effectiveUseTimer = (micState == .live) && useElapsedTimer
        let effectiveBars = (micState == .live && !effectiveUseTimer)
            ? MicLinkActivityAttributes.ContentState.normalizedBars(levelBars)
            : MicLinkActivityAttributes.ContentState.flatBars

        let shortBadgeText: String
        let statusTitle: String
        let connectionStatus: String
        let statusTone: MicLinkActivityAttributes.ContentState.StatusTone

        switch micState {
        case .live:
            shortBadgeText = "Live"
            statusTitle = "Sending Audio"
            connectionStatus = "Connected to your Mac"
            statusTone = .live

        case .muted:
            shortBadgeText = "Muted"
            statusTitle = "Muted"
            if isPaused {
                connectionStatus = pausedSubtitle(for: model.capture)
                statusTone = .warning
            } else if model.connectionPhase == .connected && model.activeLink?.macOutputAvailable == false {
                connectionStatus = "Mac output unavailable"
                statusTone = .critical
            } else if model.connectionPhase == .connected {
                // Muted and connected shows "Connected to your Mac" in normal secondary color.
                connectionStatus = "Connected to your Mac"
                statusTone = .neutral
            } else {
                connectionStatus = connectionSubtitle(for: model)
                statusTone = .warning
            }

        case .paused:
            shortBadgeText = "Paused"
            statusTitle = pausedHeadline(for: model.capture)
            // Never say "Connected to your Mac" in yellow while paused/interrupted.
            connectionStatus = pausedSubtitle(for: model.capture)
            statusTone = .warning

        case .waiting:
            shortBadgeText = waitingBadge(for: model)
            statusTitle = waitingHeadline(for: model)
            connectionStatus = waitingSubtitle(for: model)
            statusTone = (model.connectionPhase == .connected && model.activeLink?.macOutputAvailable == false)
                ? .critical
                : .warning

        case .unavailable:
            shortBadgeText = "Ended"
            statusTitle = "Session Ended"
            connectionStatus = "Open SkyMic to check your microphone"
            statusTone = .neutral
        }

        return MicLinkActivityAttributes.ContentState(
            micState: micState,
            isMuted: confirmedCaptureMuted,
            muteOrder: confirmedCaptureMuted ? muteOrder : 0,
            isCapturePaused: isPaused || isUnmuteBlockedWhileRunning,
            showFloatingWindowButton: showFloatingWindowButton,
            shortBadgeText: shortBadgeText,
            statusTitle: statusTitle,
            connectionStatus: connectionStatus,
            statusTone: statusTone,
            levelBars: effectiveBars,
            useElapsedTimer: effectiveUseTimer,
            sessionStartedAt: sessionStartedAt
        )
    }

    private static func connectionSubtitle(for model: iPadSenderModel) -> String {
        switch model.connectionPhase {
        case .connected:
            if model.activeLink?.macOutputAvailable == false {
                return "Mac output unavailable"
            }
            return "Connected to your Mac"
        case .recovering:
            return "Recovering connection"
        case .recheckingBoundary:
            return "Checking Tailscale route"
        case .connecting:
            return "Connecting to your Mac"
        case .verifying:
            return "Verifying connection"
        case .waitingForMicrophone:
            return "Starting microphone"
        case .waitingForPermission:
            return "Waiting for permission"
        case .waitingForActivation:
            return "Open SkyMic to start"
        case .stopped, .unpaired:
            return "Not connected"
        }
    }

    private static func pausedHeadline(for capture: CaptureState) -> String {
        switch capture {
        case .starting:
            return "Starting Microphone"
        case .recovering:
            return "Recovering Microphone"
        case .interrupted:
            return "Microphone Interrupted"
        case .noInputAvailable:
            return "No Microphone Input"
        case .microphoneCoveredOrMuted:
            return "Microphone Covered"
        case .needsForeground:
            return "Open SkyMic"
        default:
            return "Microphone Paused"
        }
    }

    /// For `.interrupted(reason)`, say "Another app is using it" ONLY if a specific
    /// interrupting app/call reason is known; otherwise say "Open SkyMic to resume".
    private static func interruptedSubtitle(for reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        let isKnownReason = !trimmed.isEmpty
            && lowered != "system interruption"
            && lowered != "interrupted"
            && lowered != "unknown"
            && lowered != "audio route disconnected"
        return isKnownReason ? "Another app is using it" : "Open SkyMic to resume"
    }

    private static func pausedSubtitle(for capture: CaptureState) -> String {
        switch capture {
        case .starting:
            return "Starting microphone"
        case .recovering:
            return "Restarting microphone"
        case .interrupted(let reason):
            return interruptedSubtitle(for: reason)
        case .noInputAvailable:
            return "Connect a microphone to resume"
        case .microphoneCoveredOrMuted:
            return "Uncover microphone to resume"
        case .needsForeground:
            return "Open SkyMic to resume"
        default:
            return "Open SkyMic to resume"
        }
    }

    private static func waitingBadge(for model: iPadSenderModel) -> String {
        // Keep the expanded Dynamic Island leading badge <= 7 chars so it never truncates beside
        // the camera cutout; the center headline shows the full Connecting / Recovering / Waiting text.
        switch model.connectionPhase {
        case .recheckingBoundary:
            return "Checking"
        case .recovering, .connecting, .verifying, .waitingForMicrophone,
             .connected, .waitingForPermission, .waitingForActivation, .stopped, .unpaired:
            return "Waiting"
        }
    }

    private static func waitingHeadline(for model: iPadSenderModel) -> String {
        switch model.connectionPhase {
        case .recovering:
            return "Recovering"
        case .recheckingBoundary:
            return "Checking Tailscale"
        case .connecting:
            return "Connecting"
        case .verifying:
            return "Verifying Connection"
        case .connected:
            if model.activeLink?.macOutputAvailable == false {
                return "Mac Output Unavailable"
            }
            return "Waiting for Your Mac"
        default:
            return "Waiting for Your Mac"
        }
    }

    private static func waitingSubtitle(for model: iPadSenderModel) -> String {
        switch model.connectionPhase {
        case .recovering:
            return "Reconnecting to your Mac"
        case .recheckingBoundary:
            return "Confirming Tailscale route"
        case .connecting, .verifying:
            return "Connecting to your Mac"
        case .connected:
            if model.activeLink?.macOutputAvailable == false {
                return "Check your Mac's audio device"
            }
            // Never say "Connected to your Mac" in yellow while waiting for Mac confirmation.
            return "No confirmation from the Mac yet"
        default:
            return "No confirmation from the Mac yet"
        }
    }

    // MARK: - Launch Reconciliation

    /// Ends any leftover Live Activities left behind by a previous terminated/crashed app process,
    /// supplying neutral final content.
    public func reconcileOnLaunch() {
        guard !isShutDown else { return }
        let leftovers = driver.existingActivities()
        guard !leftovers.isEmpty else { return }
        lifecycleGeneration &+= 1
        let idsToEnd = leftovers.map(\.id)
        let neutralFinal = MicLinkActivityAttributes.ContentState.unavailableFinal(sessionStartedAt: nowDate())
        metrics.leftoverEndCount += idsToEnd.count
        enqueueLifecycleOp { [weak self] in
            guard let self else { return }
            for id in idsToEnd {
                await self.driver.endActivity(id: id, finalState: neutralFinal, dismissalPolicy: .immediate)
            }
        }
    }

    // MARK: - Confirmed Snapshot & Foreground/Background Lifecycle Inputs

    public func applyConfirmedSnapshot(
        epoch: UInt64,
        captureStarted: Bool,
        model: iPadSenderModel,
        confirmedCaptureMuted: Bool,
        muteOrder: UInt64 = 0,
        showFloatingWindowButton: Bool = false
    ) {
        guard !isShutDown else { return }
        #if DEBUG
        if debugPreviewOverrideActive { return }
        #endif

        lastSnapshotEpoch = epoch
        lastSnapshotWanted = model.wanted
        lastSnapshotCaptureStarted = captureStarted
        lastSnapshotCapture = model.capture
        lastSnapshotIsAudioInterrupted = model.isAudioInterrupted
        lastSnapshotConfirmedMuted = confirmedCaptureMuted
        lastSnapshotMuteOrder = muteOrder
        lastSnapshotShowFloatingWindowButton = showFloatingWindowButton
        lastSnapshotModel = model

        let shouldRun = model.wanted && captureStarted
        guard shouldRun else {
            // Unconditionally invalidate pending lifecycle operations on every
            // transition to stopped, and clear capture-epoch session ownership.
            levelBars = MicLinkActivityAttributes.ContentState.flatBars
            currentEpoch = nil
            currentSessionID = nil
            sessionStartedAt = nil
            dismissedEpoch = nil
            systemEndedEpoch = nil
            hasEnteredBackground = false
            endCurrentAndStrayActivities()
            return
        }

        // Claim any background stop assertions belonging to prior stopped epochs
        // (e.g. a coalesced Stop/Start jumping directly from epoch 1 to epoch 3).
        let priorEpochAssertionRelease = backgroundStopCoordinator?.claimAssertions(excludingEpoch: epoch)

        let epochChanged = (currentEpoch != epoch)
        if epochChanged || currentSessionID == nil || sessionStartedAt == nil {
            currentEpoch = epoch
            if epochChanged || currentSessionID == nil {
                currentSessionID = newSessionID()
            }
            sessionStartedAt = nowDate()
            if epochChanged {
                dismissedEpoch = nil
                systemEndedEpoch = nil
            }
        }

        let startDate = effectiveSessionStartedAt()
        let targetState = Self.makeContentState(
            from: model,
            confirmedCaptureMuted: confirmedCaptureMuted,
            muteOrder: muteOrder,
            showFloatingWindowButton: showFloatingWindowButton,
            levelBars: levelBars,
            useElapsedTimer: waveformBudgetExhausted,
            sessionStartedAt: startDate
        )
        if targetState.micState != .live || waveformBudgetExhausted {
            levelBars = MicLinkActivityAttributes.ContentState.flatBars
            stopWaveformTimer()
        }

        if let existingID = currentActivityID {
            if epochChanged {
                if isAppForeground {
                    let freshState = Self.makeContentState(
                        from: model,
                        confirmedCaptureMuted: confirmedCaptureMuted,
                        muteOrder: muteOrder,
                        showFloatingWindowButton: showFloatingWindowButton,
                        levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                        useElapsedTimer: freshActivityUsesElapsedTimer,
                        sessionStartedAt: startDate
                    )
                    renewActivity(
                        epoch: epoch,
                        state: freshState,
                        countAsRenewal: false,
                        claimedAssertionRelease: priorEpochAssertionRelease
                    )
                } else {
                    endCurrentAndStrayActivities(extraAssertionRelease: priorEpochAssertionRelease)
                }
                return
            }

            if let priorEpochAssertionRelease {
                releaseAssertionAfterPendingLifecycleOps(priorEpochAssertionRelease)
            }

            // Ensure no stray second activity ever exists alongside our active one.
            endStrayActivities(keepingID: existingID)

            pushStateIfChanged(targetState)
            if targetState.micState == .live && !waveformBudgetExhausted {
                startWaveformTimerIfNeeded()
            }
            tickFreshnessRenewalIfDue()
        } else {
            // Suppress automatic recreation if the user dismissed this
            // capture epoch OR if the system ended the activity for this capture epoch
            // (recreation requires a genuine return from background or a new capture epoch).
            guard dismissedEpoch != epoch, systemEndedEpoch != epoch else {
                if let priorEpochAssertionRelease {
                    releaseAssertionAfterPendingLifecycleOps(priorEpochAssertionRelease)
                }
                return
            }
            // ActivityKit requires foreground to start a new Live Activity.
            guard isAppForeground else {
                if let priorEpochAssertionRelease {
                    releaseAssertionAfterPendingLifecycleOps(priorEpochAssertionRelease)
                }
                return
            }
            let freshState = Self.makeContentState(
                from: model,
                confirmedCaptureMuted: confirmedCaptureMuted,
                muteOrder: muteOrder,
                showFloatingWindowButton: showFloatingWindowButton,
                levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                useElapsedTimer: freshActivityUsesElapsedTimer,
                sessionStartedAt: startDate
            )
            startFreshActivity(
                epoch: epoch,
                state: freshState,
                countAsRenewal: false,
                claimedAssertionRelease: priorEpochAssertionRelease
            )
        }
    }

    /// Records a real transition to the background (`UIApplication.didEnterBackgroundNotification`).
    /// Temporary inactivity (`willResignActiveNotification`) calls `handleForegroundChanged(false)`
    /// without calling this method, so temporary overlays never clear dismissal or trigger replacement
    /// .
    public func handleDidEnterBackground() {
        guard !isShutDown else { return }
        isAppForeground = false
        #if DEBUG
        if debugPreviewOverrideActive { return }
        #endif
        hasEnteredBackground = true
    }

    public func handleForegroundChanged(_ active: Bool) {
        guard !isShutDown else { return }
        #if DEBUG
        if debugPreviewOverrideActive {
            isAppForeground = active
            return
        }
        #endif

        let wasForeground = isAppForeground
        isAppForeground = active

        if !active {
            // Temporary inactivity (`willResignActive`) sets `isAppForeground = false` without
            // setting `hasEnteredBackground`. Only `handleDidEnterBackground()` marks a real
            // background entry.
            return
        }

        let returnedFromBackground = !wasForeground && hasEnteredBackground
        hasEnteredBackground = false

        let shouldRun = lastSnapshotWanted && lastSnapshotCaptureStarted
        guard shouldRun, let model = lastSnapshotModel else {
            // Unconditionally invalidate pending lifecycle work when not running.
            endCurrentAndStrayActivities()
            return
        }

        // Clear epoch dismissal and system-ended suppression ONLY on a real
        // return from background. Temporary inactivity (`willResignActive -> didBecomeActive`)
        // must NOT undo swipe dismissal or recreate a system-ended activity.
        if returnedFromBackground {
            dismissedEpoch = nil
            systemEndedEpoch = nil
        }

        let startDate = effectiveSessionStartedAt()

        if currentActivityID == nil {
            guard dismissedEpoch != lastSnapshotEpoch, systemEndedEpoch != lastSnapshotEpoch else {
                return
            }
            let freshState = Self.makeContentState(
                from: model,
                confirmedCaptureMuted: lastSnapshotConfirmedMuted,
                muteOrder: lastSnapshotMuteOrder,
                showFloatingWindowButton: lastSnapshotShowFloatingWindowButton,
                levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                useElapsedTimer: freshActivityUsesElapsedTimer,
                sessionStartedAt: startDate
            )
            startFreshActivity(epoch: lastSnapshotEpoch, state: freshState, countAsRenewal: metrics.startCount > 0)
            return
        }

        guard let existingID = currentActivityID else { return }

        // Replace the activity much more rarely — ONLY after a real return from the
        // background AND when it is older than 4 hours, has used more than 100 updates, or was
        // ended by the system.
        guard returnedFromBackground else {
            endStrayActivities(keepingID: existingID)
            return
        }

        let systemEnded = !driver.existingActivities().contains(where: { $0.id == existingID })
        let isOlderThanThreshold: Bool
        if let startedAt = currentActivityStartedAt {
            isOlderThanThreshold = nowDate().timeIntervalSince(startedAt) > replacementAgeThresholdSeconds
        } else {
            isOlderThanThreshold = true
        }
        let usedMoreThanThreshold = activityUpdateCount > replacementUpdateCountThreshold

        if systemEnded || isOlderThanThreshold || usedMoreThanThreshold {
            let freshState = Self.makeContentState(
                from: model,
                confirmedCaptureMuted: lastSnapshotConfirmedMuted,
                muteOrder: lastSnapshotMuteOrder,
                showFloatingWindowButton: lastSnapshotShowFloatingWindowButton,
                levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                useElapsedTimer: freshActivityUsesElapsedTimer,
                sessionStartedAt: startDate
            )
            renewActivity(epoch: lastSnapshotEpoch, state: freshState, countAsRenewal: true)
        } else {
            endStrayActivities(keepingID: existingID)
            tickFreshnessRenewalIfDue()
        }
    }

    // MARK: - Intent Handling (Capture-Epoch-Scoped SessionID & Unmute MuteOrder)

    /// Handles a mute/unmute tap from the Live Activity.
    ///
    /// Rules enforced:
    /// - Validates `sessionID` against the capture epoch's `currentSessionID`, which stays stable
    ///   across activity replacements within the same capture epoch so delayed taps are never dropped.
    /// - Mute (`desiredMuted == true`) of the current epoch ALWAYS acts and never needs `muteOrder`.
    /// - Unmute (`desiredMuted == false`) MUST carry `expectedMuteOrder` matching the state it was
    ///   drawn from, requires `.running` capture that is confirmed muted, and forwards both
    ///   `expectedEpoch` and `expectedMuteOrder` so `SenderEffectRunner` re-verifies them on its
    ///   queue directly before unmuting.
    /// - Never mutates Live Activity state optimistically.
    @discardableResult
    public func handleSetMutedIntent(
        sessionID: UUID,
        desiredMuted: Bool,
        expectedMuteOrder: UInt64? = nil
    ) -> Bool {
        guard !isShutDown else {
            metrics.intentRejectedCount += 1
            return false
        }
        guard let activeSession = currentSessionID,
              activeSession == sessionID,
              let activeEpoch = currentEpoch,
              activeEpoch == lastSnapshotEpoch,
              lastSnapshotWanted,
              lastSnapshotCaptureStarted
        else {
            metrics.intentRejectedCount += 1
            return false
        }

        if desiredMuted {
            switch lastSnapshotCapture {
            case .permissionDenied, .needsUserStart, .hardwareFailure:
                metrics.intentRejectedCount += 1
                return false
            case .off, .starting, .recovering, .running, .interrupted,
                 .noInputAvailable, .microphoneCoveredOrMuted, .needsForeground:
                break
            }
            metrics.intentAcceptedCount += 1
            onRequestSetMuted(activeEpoch, true, nil)
            return true
        } else {
            // Unmuting requires confirmed live running capture, no interruption, confirmed muted, AND matching muteOrder.
            guard let expectedMuteOrder,
                  expectedMuteOrder == lastSnapshotMuteOrder,
                  iPadSenderModel.canUnmuteWhileRunning(
                      wanted: lastSnapshotWanted,
                      captureStarted: lastSnapshotCaptureStarted,
                      capture: lastSnapshotCapture,
                      isAudioInterrupted: lastSnapshotIsAudioInterrupted,
                      muted: lastSnapshotConfirmedMuted,
                      confirmedCaptureMuted: lastSnapshotConfirmedMuted
                  )
            else {
                metrics.intentRejectedCount += 1
                return false
            }
            metrics.intentAcceptedCount += 1
            onRequestSetMuted(activeEpoch, false, expectedMuteOrder)
            return true
        }
    }

    /// Handles a "Floating window" tap from the expanded Live Activity or Lock Screen.
    /// Validates against the capture epoch's `currentSessionID` (preserved across activity
    /// replacements) and forwards the capture epoch.
    @discardableResult
    public func handleOpenFloatingWindowIntent(sessionID: UUID) -> Bool {
        guard !isShutDown else {
            metrics.intentRejectedCount += 1
            return false
        }
        guard let activeSession = currentSessionID,
              activeSession == sessionID,
              let activeEpoch = currentEpoch,
              activeEpoch == lastSnapshotEpoch,
              lastSnapshotWanted,
              lastSnapshotCaptureStarted
        else {
            metrics.intentRejectedCount += 1
            return false
        }
        metrics.intentAcceptedCount += 1
        onRequestOpenFloatingWindow(activeEpoch)
        return true
    }

    // MARK: - Waveform Sampling

    /// Samples one input level reading and pushes a Live Activity update ONLY when truly sending
    /// (`micState == .live`), the quantized bars changed, total used updates are below the 200-update
    /// reserve threshold, and the 120-update waveform cap has not been exhausted. Every wave update,
    /// every silence flattening, and the 120th switch to `Text(sessionStartedAt, style: .timer)`
    /// counts toward the 120 cap.
    public func sampleWaveformLevel(_ rawLevelDBFS: Float?) {
        guard !isShutDown else { return }
        #if DEBUG
        if debugPreviewOverrideActive { return }
        #endif
        guard currentActivityID != nil,
              lastSnapshotWanted,
              lastSnapshotCaptureStarted,
              lastSnapshotCapture == .running,
              !lastSnapshotConfirmedMuted,
              let model = lastSnapshotModel,
              model.isSending,
              !model.isCaptureKnownPause
        else {
            return
        }

        guard !waveformBudgetExhausted else {
            stopWaveformTimer()
            return
        }

        let bar = MicLinkActivityAttributes.ContentState.quantizeLevel(dBFS: rawLevelDBFS.map(Double.init))
        if bar == 0 && levelBars.allSatisfy({ $0 == 0 }) {
            // Already flat during silence -> zero ActivityKit updates.
            metrics.updateSkippedUnchangedCount += 1
            return
        }

        // Collapse straight to flat in 1 update on silence; shift bars during active speech.
        // Every wave update AND every flattening counts toward `maxWaveformUpdatesPerActivity`.
        let nextBars: [UInt8]
        if bar == 0 {
            nextBars = MicLinkActivityAttributes.ContentState.flatBars
        } else {
            nextBars = MicLinkActivityAttributes.ContentState.appendingLevel(bar, to: levelBars)
        }

        if nextBars == levelBars {
            metrics.updateSkippedUnchangedCount += 1
            return
        }

        let startDate = effectiveSessionStartedAt()

        if freshActivityUsesElapsedTimer {
            levelBars = MicLinkActivityAttributes.ContentState.flatBars
            stopWaveformTimer()
            return
        }

        let nextCount = activityWaveformUpdateCount + 1
        let nextTotalCount = activityUpdateCount + 1
        if nextCount >= maxWaveformUpdatesPerActivity || nextTotalCount >= reserveOnlyUpdateThreshold {
            // Final allowed update before either the 120-wave cap or the 200-update total budget
            // runs out: switch cleanly to the native running-time timer inside the budget so
            // nothing looks frozen and zero further waveform updates are ever sent on this activity.
            activityWaveformUpdateCount = nextCount
            levelBars = MicLinkActivityAttributes.ContentState.flatBars
            stopWaveformTimer()
            metrics.waveformUpdateCountTotal += 1
            recordWaveformBudgetExhaustedIfNeeded()
            let timerState = Self.makeContentState(
                from: model,
                confirmedCaptureMuted: false,
                muteOrder: lastSnapshotMuteOrder,
                showFloatingWindowButton: lastSnapshotShowFloatingWindowButton,
                levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                useElapsedTimer: true,
                sessionStartedAt: startDate
            )
            pushStateIfChanged(timerState)
            return
        }

        let candidate = Self.makeContentState(
            from: model,
            confirmedCaptureMuted: false,
            muteOrder: lastSnapshotMuteOrder,
            showFloatingWindowButton: lastSnapshotShowFloatingWindowButton,
            levelBars: nextBars,
            useElapsedTimer: false,
            sessionStartedAt: startDate
        )
        if candidate == lastPushedState {
            levelBars = nextBars
            metrics.updateSkippedUnchangedCount += 1
            return
        }

        levelBars = nextBars
        activityWaveformUpdateCount = nextCount
        metrics.waveformUpdateCountTotal += 1
        pushStateIfChanged(candidate)
    }

    // MARK: - Periodic Freshness Renewal

    /// Pushes a freshness-deadline extension (carrying any text changes that waited in reserve mode)
    /// if the current activity has been quiet for at least `freshnessRenewalIntervalSeconds`.
    public func tickFreshnessRenewalIfDue() {
        guard !isShutDown,
              currentActivityID != nil,
              let state = latestDesiredState ?? lastPushedState,
              let startedAt = currentActivityStartedAt,
              let lastSent = lastActivityUpdateSentAt
        else {
            return
        }
        let now = nowDate()
        let hardEnd = startedAt.addingTimeInterval(Self.systemMaxActivityDurationSeconds)
        guard now < hardEnd else { return }
        guard now.timeIntervalSince(lastSent) >= freshnessRenewalIntervalSeconds else { return }

        metrics.freshnessRenewalCount += 1
        pushStateIfChanged(state, forceFreshnessUpdate: true)
    }

    // MARK: - Teardown & Deterministic Test Flush

    public func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        stopWaveformTimer()
        stopFreshnessTimer()
        cancelStateObservation?()
        cancelStateObservation = nil
        cancelActiveUpdateWorker()
        lifecycleGeneration &+= 1

        let existingIDs = Set(driver.existingActivities().map(\.id) + (currentActivityID.map { [$0] } ?? []))
        let neutralFinal = MicLinkActivityAttributes.ContentState.unavailableFinal(sessionStartedAt: sessionStartedAt ?? nowDate())
        currentActivityID = nil
        currentSessionID = nil
        currentEpoch = nil
        currentActivityStartedAt = nil
        currentStaleDate = nil
        lastActivityUpdateSentAt = nil
        lastPushedState = nil
        latestDesiredState = nil
        sessionStartedAt = nil
        dismissedEpoch = nil
        systemEndedEpoch = nil
        hasEnteredBackground = false

        if !existingIDs.isEmpty {
            let releaseAssertion = backgroundStopCoordinator?.claimOrAcquireForActivityEnd()
            metrics.endCount += existingIDs.count
            let sortedIDs = existingIDs.sorted()
            enqueueLifecycleOp { [weak self] in
                defer { releaseAssertion?() }
                guard let self else { return }
                for id in sortedIDs {
                    await self.driver.endActivity(id: id, finalState: neutralFinal, dismissalPolicy: .immediate)
                }
            }
        } else if let releaseAssertion = backgroundStopCoordinator?.drainAcquiredAssertions() {
            releaseAssertionAfterPendingLifecycleOps(releaseAssertion)
        }
    }

    /// Awaits completion of all queued async lifecycle and update operations (useful in unit tests).
    public func flushPendingOperations() async {
        while true {
            let chain = lifecycleChain
            let worker = activeUpdateWorker
            if let chain {
                await chain.value
            }
            if let worker {
                await worker.task.value
            }
            if lifecycleChain == chain && activeUpdateWorker?.id == worker?.id {
                break
            }
        }
    }

    // MARK: - Debug Preview Helper (Simulator Screenshot & Rate Verification Only)

    #if DEBUG
    public func debugApplyPreviewState(
        _ state: MicLinkActivityAttributes.ContentState,
        epoch: UInt64 = 999,
        customStaleDate: Date? = nil
    ) {
        debugPreviewOverrideActive = true
        stopWaveformTimer()
        stopFreshnessTimer()
        lastSnapshotEpoch = epoch
        lastSnapshotWanted = true
        lastSnapshotCaptureStarted = true
        lastSnapshotConfirmedMuted = state.isMuted
        lastSnapshotMuteOrder = state.muteOrder
        lastSnapshotShowFloatingWindowButton = state.showFloatingWindowButton
        lastSnapshotCapture = state.isCapturePaused ? .interrupted("Phone call") : .running
        levelBars = state.levelBars
        if currentEpoch != epoch || currentSessionID == nil {
            currentEpoch = epoch
            currentSessionID = newSessionID()
        }
        sessionStartedAt = state.sessionStartedAt

        if currentActivityID == nil {
            startFreshActivity(epoch: epoch, state: state, countAsRenewal: false, customStaleDate: customStaleDate)
        } else {
            pushStateIfChanged(state, forceFreshnessUpdate: true, customStaleDate: customStaleDate)
        }
    }

    public func debugPushDirectContentState(_ state: MicLinkActivityAttributes.ContentState) {
        guard currentActivityID != nil else { return }
        pushStateIfChanged(state)
    }

    public func debugClearPreviewOverride() {
        debugPreviewOverrideActive = false
        currentEpoch = nil
        currentSessionID = nil
        sessionStartedAt = nil
        dismissedEpoch = nil
        systemEndedEpoch = nil
        endCurrentAndStrayActivities()
    }
    #endif

    // MARK: - Internal Serialized ActivityKit Operations

    private var projectedUsedUpdates: Int {
        activityUpdateCount + (pendingUpdate != nil ? 1 : 0)
    }

    private var freshActivityUsesElapsedTimer: Bool {
        maxWaveformUpdatesPerActivity == 0 || reserveOnlyUpdateThreshold == 0
    }

    private func recordWaveformBudgetExhaustedIfNeeded() {
        guard !hasRecordedWaveformBudgetExhausted else { return }
        hasRecordedWaveformBudgetExhausted = true
        metrics.waveformBudgetExhaustedCount += 1
    }

    private func cancelActiveUpdateWorker() {
        pendingUpdate = nil
        activeUpdateWorker?.task.cancel()
        activeUpdateWorker = nil
    }

    private func releaseAssertionAfterPendingLifecycleOps(_ release: @escaping @Sendable () -> Void) {
        if lifecycleChain == nil {
            release()
        } else {
            enqueueLifecycleOp {
                release()
            }
        }
    }

    private func startFreshActivity(
        epoch: UInt64,
        state: MicLinkActivityAttributes.ContentState,
        countAsRenewal: Bool,
        customStaleDate: Date? = nil,
        claimedAssertionRelease: (@Sendable () -> Void)? = nil
    ) {
        guard driver.areActivitiesEnabled else {
            if let claimedAssertionRelease {
                releaseAssertionAfterPendingLifecycleOps(claimedAssertionRelease)
            }
            return
        }
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        stopWaveformTimer()
        stopFreshnessTimer()
        cancelStateObservation?()
        cancelStateObservation = nil
        cancelActiveUpdateWorker()

        let straysToEnd = driver.existingActivities().map(\.id)
        let neutralFinal = MicLinkActivityAttributes.ContentState.unavailableFinal(sessionStartedAt: effectiveSessionStartedAt())
        currentActivityID = nil
        currentActivityStartedAt = nil
        currentStaleDate = nil
        lastActivityUpdateSentAt = nil
        lastPushedState = nil
        latestDesiredState = nil

        enqueueLifecycleOp { [weak self] in
            defer { claimedAssertionRelease?() }
            guard let self else { return }
            for id in straysToEnd {
                await self.driver.endActivity(id: id, finalState: neutralFinal, dismissalPolicy: .immediate)
            }
            guard !self.isShutDown, self.lifecycleGeneration == gen else { return }
            self.requestSingleActivityNow(
                epoch: epoch,
                state: state,
                countAsRenewal: countAsRenewal,
                generation: gen,
                customStaleDate: customStaleDate
            )
        }
    }

    private func renewActivity(
        epoch: UInt64,
        state: MicLinkActivityAttributes.ContentState,
        countAsRenewal: Bool,
        claimedAssertionRelease: (@Sendable () -> Void)? = nil
    ) {
        guard driver.areActivitiesEnabled else {
            if let claimedAssertionRelease {
                releaseAssertionAfterPendingLifecycleOps(claimedAssertionRelease)
            }
            return
        }
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        stopWaveformTimer()
        stopFreshnessTimer()
        cancelStateObservation?()
        cancelStateObservation = nil
        cancelActiveUpdateWorker()

        var idsToEnd = Set(driver.existingActivities().map(\.id))
        if let currentID = currentActivityID {
            idsToEnd.insert(currentID)
        }
        let sortedToEnd = idsToEnd.sorted()
        let neutralFinal = MicLinkActivityAttributes.ContentState.unavailableFinal(sessionStartedAt: effectiveSessionStartedAt())

        // Clear only activity-instance fields; keep `currentEpoch`, `currentSessionID`,
        // and `sessionStartedAt` intact across replacement!
        currentActivityID = nil
        currentActivityStartedAt = nil
        currentStaleDate = nil
        lastActivityUpdateSentAt = nil
        lastPushedState = nil
        latestDesiredState = nil

        enqueueLifecycleOp { [weak self] in
            defer { claimedAssertionRelease?() }
            guard let self else { return }
            for id in sortedToEnd {
                await self.driver.endActivity(id: id, finalState: neutralFinal, dismissalPolicy: .immediate)
            }
            guard !self.isShutDown, self.lifecycleGeneration == gen else { return }
            self.requestSingleActivityNow(
                epoch: epoch,
                state: state,
                countAsRenewal: countAsRenewal,
                generation: gen
            )
        }
    }

    private func requestSingleActivityNow(
        epoch: UInt64,
        state: MicLinkActivityAttributes.ContentState,
        countAsRenewal: Bool,
        generation: UInt64,
        customStaleDate: Date? = nil
    ) {
        // Recheck shutdown, generation, enabled, wanted, captureStarted, epoch,
        // dismissal, and foreground immediately before calling `requestActivity`.
        guard !isShutDown,
              lifecycleGeneration == generation,
              driver.areActivitiesEnabled
        else {
            return
        }

        let isPreview: Bool
        #if DEBUG
        isPreview = debugPreviewOverrideActive
        #else
        isPreview = false
        #endif

        let effectiveState: MicLinkActivityAttributes.ContentState
        if !isPreview {
            guard lastSnapshotWanted,
                  lastSnapshotCaptureStarted,
                  lastSnapshotEpoch == epoch,
                  currentEpoch == epoch,
                  isAppForeground,
                  dismissedEpoch != epoch,
                  systemEndedEpoch != epoch
            else {
                return
            }
            if let latestModel = lastSnapshotModel {
                effectiveState = Self.makeContentState(
                    from: latestModel,
                    confirmedCaptureMuted: lastSnapshotConfirmedMuted,
                    muteOrder: lastSnapshotMuteOrder,
                    showFloatingWindowButton: lastSnapshotShowFloatingWindowButton,
                    levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                    useElapsedTimer: freshActivityUsesElapsedTimer,
                    sessionStartedAt: effectiveSessionStartedAt()
                )
            } else {
                effectiveState = state
            }
        } else {
            effectiveState = state
        }

        // Reuse the capture epoch's `currentSessionID` across replacements.
        let sessionID: UUID
        if let existingSession = currentSessionID {
            sessionID = existingSession
        } else {
            let fresh = newSessionID()
            currentSessionID = fresh
            sessionID = fresh
        }

        let startedAt = nowDate()
        let staleDate = customStaleDate ?? computeFreshnessDeadline(from: startedAt, activityStartedAt: startedAt)

        do {
            let handle = try driver.requestActivity(
                attributes: MicLinkActivityAttributes(sessionID: sessionID),
                state: effectiveState,
                staleDate: staleDate
            )
            // ONLY a successful activity creation/replacement resets the wave and update counts.
            currentActivityID = handle.id
            currentActivityStartedAt = startedAt
            currentStaleDate = staleDate
            lastActivityUpdateSentAt = startedAt
            lastPushedState = effectiveState
            latestDesiredState = effectiveState
            levelBars = effectiveState.levelBars
            activityWaveformUpdateCount = 0
            activityUpdateCount = 0
            hasRecordedWaveformBudgetExhausted = false
            metrics.startCount += 1
            if countAsRenewal {
                metrics.renewCount += 1
            }
            metrics.lastStartErrorDescription = nil

            cancelStateObservation = driver.observeActivityState(id: handle.id) { [weak self] nextState in
                self?.handleSystemActivityStateChanged(id: handle.id, state: nextState)
            }

            if !isPreview {
                scheduleFreshnessTimer()
                if effectiveState.micState == .live && !waveformBudgetExhausted {
                    startWaveformTimerIfNeeded()
                }
            }
        } catch {
            // Keep prior `activityWaveformUpdateCount` and `activityUpdateCount` untouched on failure.
            metrics.lastStartErrorDescription = String(describing: error)
        }
    }

    private func endCurrentAndStrayActivities(extraAssertionRelease: (@Sendable () -> Void)? = nil) {
        // Always bump generation even when no activity is currently tracked or enumerable.
        lifecycleGeneration &+= 1
        stopWaveformTimer()
        stopFreshnessTimer()
        cancelStateObservation?()
        cancelStateObservation = nil
        cancelActiveUpdateWorker()

        var idsToEnd = Set(driver.existingActivities().map(\.id))
        if let currentID = currentActivityID {
            idsToEnd.insert(currentID)
        }
        let neutralFinal = MicLinkActivityAttributes.ContentState.unavailableFinal(sessionStartedAt: sessionStartedAt ?? nowDate())
        currentActivityID = nil
        currentActivityStartedAt = nil
        currentStaleDate = nil
        lastActivityUpdateSentAt = nil
        lastPushedState = nil
        latestDesiredState = nil

        guard !idsToEnd.isEmpty else {
            // Drain and release any pre-acquired stop assertions (and any extra prior-epoch release).
            let combined = BackgroundStopAssertionCoordinator.combineOptional([
                extraAssertionRelease,
                backgroundStopCoordinator?.drainAcquiredAssertions(),
            ])
            if let combined {
                releaseAssertionAfterPendingLifecycleOps(combined)
            }
            return
        }

        // Claim pre-acquired stop assertions (or acquire a bounded one) and hold them
        // until every `endActivity` completes.
        let claimed = extraAssertionRelease ?? backgroundStopCoordinator?.claimOrAcquireForActivityEnd()
        let combined = BackgroundStopAssertionCoordinator.combineOptional([
            claimed,
            extraAssertionRelease != nil ? backgroundStopCoordinator?.drainAcquiredAssertions() : nil,
        ])
        metrics.endCount += idsToEnd.count
        let sortedIDs = idsToEnd.sorted()
        enqueueLifecycleOp { [weak self] in
            defer { combined?() }
            guard let self else { return }
            for id in sortedIDs {
                await self.driver.endActivity(id: id, finalState: neutralFinal, dismissalPolicy: .immediate)
            }
        }
    }

    private func endStrayActivities(keepingID: String) {
        let strays = driver.existingActivities().map(\.id).filter { $0 != keepingID }
        guard !strays.isEmpty else { return }
        let neutralFinal = MicLinkActivityAttributes.ContentState.unavailableFinal(sessionStartedAt: effectiveSessionStartedAt())
        metrics.endCount += strays.count
        enqueueLifecycleOp { [weak self] in
            guard let self else { return }
            for id in strays {
                await self.driver.endActivity(id: id, finalState: neutralFinal, dismissalPolicy: .immediate)
            }
        }
    }

    private func handleSystemActivityStateChanged(id: String, state: LiveActivitySystemState) {
        guard !isShutDown, id == currentActivityID else { return }
        switch state {
        case .ended, .dismissed:
            let endedEpoch = currentEpoch ?? lastSnapshotEpoch
            stopWaveformTimer()
            stopFreshnessTimer()
            cancelStateObservation?()
            cancelStateObservation = nil
            cancelActiveUpdateWorker()
            lifecycleGeneration &+= 1
            currentActivityID = nil
            currentActivityStartedAt = nil
            currentStaleDate = nil
            lastActivityUpdateSentAt = nil
            lastPushedState = nil
            latestDesiredState = nil
            // Keep `currentEpoch`, `currentSessionID`, and `sessionStartedAt` while
            // the capture epoch is still running so a mute of the current epoch always acts.

            if state == .dismissed {
                dismissedEpoch = endedEpoch
            } else {
                // / A system-ended activity (e.g. Apple's 8-hour ceiling)
                // must NEVER be recreated immediately in the foreground or by subsequent telemetry;
                // only a real return from background or a new capture epoch may recreate it.
                systemEndedEpoch = endedEpoch
            }
            return
        case .active, .stale, .pending:
            break
        }
    }

    private func pushStateIfChanged(
        _ state: MicLinkActivityAttributes.ContentState,
        forceFreshnessUpdate: Bool = false,
        customStaleDate: Date? = nil
    ) {
        let isPreview: Bool
        #if DEBUG
        isPreview = debugPreviewOverrideActive
        #else
        isPreview = false
        #endif

        latestDesiredState = state
        guard currentActivityID != nil else { return }
        if !forceFreshnessUpdate && state == lastPushedState {
            metrics.updateSkippedUnchangedCount += 1
            return
        }

        // From 200 used updates onward, send ONLY control changes
        // (muted / live / stopped, muteOrder, Unmute eligibility, or showFloatingWindowButton)
        // and periodic freshness renewals; hold cosmetic text changes until the next qualifying
        // change or renewal.
        if !forceFreshnessUpdate && projectedUsedUpdates >= reserveOnlyUpdateThreshold {
            let reference = lastPushedState
            let muteChanged = (reference?.isMuted != state.isMuted)
            let liveChanged = ((reference?.micState == .live) != (state.micState == .live))
            let muteOrderChanged = (reference?.muteOrder != state.muteOrder)
            let unmuteEligibilityChanged = (reference?.isUnmuteDisabled != state.isUnmuteDisabled)
            let floatingWindowButtonChanged = (reference?.showFloatingWindowButton != state.showFloatingWindowButton)
            guard muteChanged
                || liveChanged
                || muteOrderChanged
                || unmuteEligibilityChanged
                || floatingWindowButtonChanged
            else {
                metrics.updateDeferredByReserveCount += 1
                return
            }
        }

        // If sending this update exhausts either the 120-wave cap or the 200-update total budget
        // while live, switch to the elapsed timer inside this same update so the waveform never
        // freezes and the switch fits inside the budget.
        var effectiveState = state
        let exhaustsBudgetAfterThisUpdate =
            activityWaveformUpdateCount >= maxWaveformUpdatesPerActivity
            || (activityUpdateCount + 1) >= reserveOnlyUpdateThreshold
        if !isPreview
            && exhaustsBudgetAfterThisUpdate
            && effectiveState.micState == .live
            && !effectiveState.useElapsedTimer
        {
            effectiveState = MicLinkActivityAttributes.ContentState(
                micState: effectiveState.micState,
                isMuted: effectiveState.isMuted,
                muteOrder: effectiveState.muteOrder,
                isCapturePaused: effectiveState.isCapturePaused,
                showFloatingWindowButton: effectiveState.showFloatingWindowButton,
                shortBadgeText: effectiveState.shortBadgeText,
                statusTitle: effectiveState.statusTitle,
                connectionStatus: effectiveState.connectionStatus,
                statusTone: effectiveState.statusTone,
                levelBars: MicLinkActivityAttributes.ContentState.flatBars,
                useElapsedTimer: true,
                sessionStartedAt: effectiveState.sessionStartedAt
            )
            levelBars = MicLinkActivityAttributes.ContentState.flatBars
            stopWaveformTimer()
            recordWaveformBudgetExhaustedIfNeeded()
            if !forceFreshnessUpdate && effectiveState == lastPushedState {
                latestDesiredState = effectiveState
                metrics.updateSkippedUnchangedCount += 1
                return
            }
        }

        let now = nowDate()
        let startedAt = currentActivityStartedAt ?? now
        let nextStaleDate = customStaleDate ?? computeFreshnessDeadline(from: now, activityStartedAt: startedAt)
        let gen = lifecycleGeneration

        latestDesiredState = effectiveState
        lastPushedState = effectiveState
        currentStaleDate = nextStaleDate
        lastActivityUpdateSentAt = now
        pendingUpdate = PendingUpdate(state: effectiveState, staleDate: nextStaleDate, generation: gen)
        metrics.updateAttemptCount += 1

        #if DEBUG
        if !debugPreviewOverrideActive {
            scheduleFreshnessTimer()
        }
        #else
        scheduleFreshnessTimer()
        #endif

        // One update worker per activity generation with immutable identity & generation.
        if let worker = activeUpdateWorker, worker.generation == gen {
            return
        }

        activeUpdateWorker?.task.cancel()
        let workerID = UUID()
        let workerGen = gen
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeUpdateWorker?.id == workerID {
                    self.activeUpdateWorker = nil
                }
            }
            while true {
                guard !self.isShutDown,
                      !Task.isCancelled,
                      self.activeUpdateWorker?.id == workerID,
                      self.lifecycleGeneration == workerGen,
                      let activityID = self.currentActivityID,
                      let next = self.pendingUpdate,
                      next.generation == workerGen
                else {
                    break
                }
                self.pendingUpdate = nil
                self.activityUpdateCount += 1

                await self.driver.updateActivity(id: activityID, state: next.state, staleDate: next.staleDate)

                guard !self.isShutDown,
                      !Task.isCancelled,
                      self.activeUpdateWorker?.id == workerID,
                      self.lifecycleGeneration == workerGen
                else {
                    break
                }
                self.metrics.updateCompletedCount += 1
            }
        }
        activeUpdateWorker = UpdateWorker(id: workerID, generation: workerGen, task: task)
    }

    private func computeFreshnessDeadline(from now: Date, activityStartedAt: Date) -> Date {
        let leaseEnd = now.addingTimeInterval(freshnessLeaseSeconds)
        let hardEnd = activityStartedAt.addingTimeInterval(Self.systemMaxActivityDurationSeconds)
        return min(leaseEnd, hardEnd)
    }

    private func effectiveSessionStartedAt() -> Date {
        if let sessionStartedAt {
            return sessionStartedAt
        }
        let now = nowDate()
        sessionStartedAt = now
        return now
    }

    private func enqueueLifecycleOp(_ op: @escaping @MainActor () async -> Void) {
        let previous = lifecycleChain
        lifecycleChain = Task { @MainActor in
            if let previous {
                await previous.value
            }
            await op()
        }
    }

    private func startWaveformTimerIfNeeded() {
        guard waveformTimer == nil,
              !isShutDown,
              !waveformBudgetExhausted
        else {
            return
        }
        restartWaveformTimer()
    }

    private func restartWaveformTimer() {
        stopWaveformTimer()
        guard !waveformBudgetExhausted else { return }
        let intervalMs = Int(clamping: waveformUpdateIntervalMs)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(25, max(5, intervalMs / 8)))
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sampleWaveformLevel(self.levelDBFSProvider())
            }
        }
        waveformTimer = timer
        timer.resume()
    }

    private func stopWaveformTimer() {
        waveformTimer?.cancel()
        waveformTimer = nil
    }

    private func scheduleFreshnessTimer() {
        stopFreshnessTimer()
        guard !isShutDown, currentActivityID != nil else { return }
        let delayMs = Int(clamping: Int64((freshnessRenewalIntervalSeconds * 1000.0).rounded()))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(max(1_000, delayMs)),
            leeway: .seconds(5)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.tickFreshnessRenewalIfDue()
            }
        }
        freshnessTimer = timer
        timer.resume()
    }

    private func stopFreshnessTimer() {
        freshnessTimer?.cancel()
        freshnessTimer = nil
    }
}
