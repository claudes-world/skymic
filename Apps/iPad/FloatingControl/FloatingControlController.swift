// SPDX-License-Identifier: MIT
import AVFoundation
import AVKit
import CoreMedia
import Foundation
import Observation
import os
import QuartzCore
import UIKit

/// Narrow adapter over `AVSampleBufferVideoRenderer` enabling deterministic backpressure,
/// readiness, failure, and stale-image flush tests without private AVFoundation mocks.
@MainActor
protocol FloatingVideoFrameSink: AnyObject {
    var isReadyForMoreMediaData: Bool { get }
    var needsFlush: Bool { get }
    var isFailed: Bool { get }
    func flush(removingDisplayedImage: Bool)
    func enqueue(_ sampleBuffer: CMSampleBuffer)
    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void)
    func stopRequestingMediaData()
}

@MainActor
private final class AVSampleBufferVideoRendererSink: FloatingVideoFrameSink {
    private let videoRenderer: AVSampleBufferVideoRenderer

    init(videoRenderer: AVSampleBufferVideoRenderer) {
        self.videoRenderer = videoRenderer
    }

    var isReadyForMoreMediaData: Bool {
        videoRenderer.isReadyForMoreMediaData
    }

    var needsFlush: Bool {
        videoRenderer.status == .failed || videoRenderer.requiresFlushToResumeDecoding
    }

    var isFailed: Bool {
        videoRenderer.status == .failed
    }

    func flush(removingDisplayedImage: Bool) {
        if removingDisplayedImage {
            videoRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            videoRenderer.flush()
        }
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        videoRenderer.enqueue(sampleBuffer)
    }

    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {
        videoRenderer.requestMediaDataWhenReady(on: queue, using: block)
    }

    func stopRequestingMediaData() {
        videoRenderer.stopRequestingMediaData()
    }
}

/// Self-contained Picture-in-Picture floating mute control built on `AVPictureInPictureController`
/// + `AVSampleBufferDisplayLayer` (video-only, zero audio).
///
/// Domain boundary:
/// - Confirmed input: `update(_ input: FloatingControlInput)` (capture state, muted, input level)
/// - Single mute output: `onRequestMuted: ((Bool) -> Void)?` (`playing == unmuted`, `paused == muted`)
/// - Lifecycle/system notifications from host: audio interruptions, media services reset, explicit user actions
/// - Zero knowledge of capture, networking, or `AVAudioSession`.
@MainActor
@Observable
public final class FloatingControlController: NSObject {
    /// Finite playback window duration supplied to AVKit (24 hours).
    public static let playbackRangeDurationSeconds: Double = 86_400
    /// Lead time before finite playback range expiry when the range is renewed via `invalidatePlaybackState()`.
    public static let playbackRangeRenewalLeadSeconds: Double = 3_600

    /// The one domain output: requests the owner to set mute `true` or `false`.
    /// Every explicit local action (including unchanged values) is forwarded in FIFO order.
    public var onRequestMuted: ((Bool) -> Void)?

    /// Structured mute output carrying origin and two-tap confirmation.
    /// When set, `execute(_:)` invokes `onMuteAction` instead of `onRequestMuted`.
    public var onMuteAction: ((FloatingMuteAction) -> Void)?

    /// Called whenever `windowStatus` changes (e.g., to reconcile background timers on `.open`/`.suspended`/`.ready`).
    public var onWindowStatusChanged: ((FloatingWindowStatus) -> Void)?

    /// Called whenever `requiresTwoTapUnmute` changes so the host can persist it alongside mute.
    public var onRequiresTwoTapUnmuteChanged: ((Bool) -> Void)?

    /// Called for every floating-window callback/disposition for session diagnostics (no audio, nothing private).
    public var onCallback: ((FloatingCallbackRecord) -> Void)?

    /// Called when an open/starting floating window finishes stopping after `isEnabled` becomes `false`,
    /// or immediately when disabled while already closed.
    var onDisableTeardownCompleted: (() -> Void)?

    /// True after `isEnabled` was set to `false` while the PiP window was open or transitioning,
    /// until AVKit reports stop (or forced shutdown cleanup).
    var isAwaitingStopTeardown: Bool {
        isAwaitingStopForDisable
    }

    /// Layer-backed `UIView` whose backing layer is the `AVSampleBufferDisplayLayer`.
    @ObservationIgnored public let hostView: FloatingControlLayerHostUIView

    public var displayLayer: AVSampleBufferDisplayLayer {
        hostView.displayLayer
    }

    public var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            applyEnabledChange()
        }
    }

    public private(set) var isPictureInPictureSupported: Bool
    public private(set) var isPictureInPicturePossible: Bool = false
    public private(set) var windowStatus: FloatingWindowStatus = .disabled
    public private(set) var displayState: FloatingDisplayState = .off
    public private(set) var isPlaybackPaused: Bool = true
    public private(set) var isUnmuteArmed: Bool = false
    public private(set) var requiresTwoTapUnmute: Bool = false
    public private(set) var isAudioInterrupted: Bool = false
    public private(set) var playEligibility: FloatingPlayEligibility = .refusedWindowClosed
    public private(set) var lastRenderedFrameSpec: FloatingFrameSpec?
    public private(set) var renderedFrameCount: Int = 0
    public private(set) var lastRenderSize: CMVideoDimensions?
    public private(set) var playbackStateInvalidationCount: Int = 0

    public var isWindowOpen: Bool {
        windowStatus.isOpen
    }

    public var isWindowActivelyVisible: Bool {
        windowStatus.isActivelyVisible
    }

    /// Current playback clock value used for frame presentation timestamps and AVKit's finite time range.
    public var currentPlaybackTime: CMTime {
        if let playbackTimeProvider {
            return playbackTimeProvider()
        }
        if let timebase = controlTimebase {
            return CMTimebaseGetTime(timebase)
        }
        return CMClockGetTime(CMClockGetHostTimeClock())
    }

    #if DEBUG
    var hasPendingFrameRetryTimerForTesting: Bool {
        frameRetryTimer != nil
    }

    var hasPendingUnmuteArmTimerForTesting: Bool {
        unmuteArmTimeoutTimer != nil
    }

    var frameRetryAttemptForTesting: Int {
        stateMachine.frameRetryAttempt
    }

    var stateMachineLastRenderedFrameForTesting: FloatingFrameSpec? {
        stateMachine.lastRenderedFrame
    }

    var stateMachinePendingFrameForTesting: FloatingFrameSpec? {
        stateMachine.pendingFrame
    }

    var pipControllerForTesting: AVPictureInPictureController? {
        pipController
    }

    var hasAnyActiveTimerForTesting: Bool {
        levelThrottleTimer != nil
            || frameRetryTimer != nil
            || unmuteArmTimeoutTimer != nil
            || postOpenGuardTimer != nil
            || playbackRangeRenewalTimer != nil
    }

    var hasAnyActiveKVOObservationForTesting: Bool {
        possibleObservation != nil
            || activeObservation != nil
            || suspendedObservation != nil
    }
    #endif

    @ObservationIgnored private var stateMachine: FloatingControlStateMachine
    @ObservationIgnored private let renderer: FloatingControlFrameRenderer
    @ObservationIgnored private let frameSink: FloatingVideoFrameSink
    @ObservationIgnored private let sampleBufferFactory: (FloatingFrameSpec, CMTime) -> CMSampleBuffer?
    @ObservationIgnored private let nowNs: () -> UInt64
    @ObservationIgnored private let playbackTimeProvider: (() -> CMTime)?
    /// Thread-safe flag recording any observed `isPictureInPictureSuspended == true` onset
    /// synchronously on the observer's thread so a brief `true -> false` suspension before the
    /// main actor runs is still consumed before Play.
    @ObservationIgnored private let pendingSuspensionOnsetLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    #if DEBUG
    @ObservationIgnored private var liveSuspensionProviderForTesting: (() -> Bool)?
    @ObservationIgnored private var simulatedSuspendedForTesting: Bool?
    #endif
    @ObservationIgnored private var controlTimebase: CMTimebase?
    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private var activePlaybackTimeRange: CMTimeRange?
    @ObservationIgnored private nonisolated(unsafe) var possibleObservation: NSKeyValueObservation?
    @ObservationIgnored private nonisolated(unsafe) var activeObservation: NSKeyValueObservation?
    @ObservationIgnored private nonisolated(unsafe) var suspendedObservation: NSKeyValueObservation?
    @ObservationIgnored private nonisolated(unsafe) var rendererObservers: [NSObjectProtocol] = []
    @ObservationIgnored private nonisolated(unsafe) var levelThrottleTimer: DispatchSourceTimer?
    @ObservationIgnored private nonisolated(unsafe) var frameRetryTimer: DispatchSourceTimer?
    @ObservationIgnored private nonisolated(unsafe) var unmuteArmTimeoutTimer: DispatchSourceTimer?
    @ObservationIgnored private nonisolated(unsafe) var postOpenGuardTimer: DispatchSourceTimer?
    @ObservationIgnored private nonisolated(unsafe) var playbackRangeRenewalTimer: DispatchSourceTimer?
    @ObservationIgnored private var isWaitingForRendererReadiness: Bool = false
    @ObservationIgnored private var isLayerAttachedToWindow: Bool = false
    @ObservationIgnored private var hasNonZeroLayout: Bool = false
    @ObservationIgnored private var isAwaitingStopForDisable: Bool = false

    public convenience init(
        isSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported(),
        nowNs: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        playbackTime: (() -> CMTime)? = nil
    ) {
        self.init(
            isSupported: isSupported,
            nowNs: nowNs,
            playbackTime: playbackTime,
            renderer: FloatingControlFrameRenderer(),
            frameSink: nil,
            sampleBufferFactory: nil,
            installAppLifecycleObservers: true
        )
    }

    #if DEBUG
    convenience init(
        isSupported: Bool,
        nowNs: @escaping () -> UInt64,
        playbackTime: (() -> CMTime)? = nil,
        renderer: FloatingControlFrameRenderer = FloatingControlFrameRenderer(),
        frameSink: FloatingVideoFrameSink? = nil,
        sampleBufferFactory: ((FloatingFrameSpec, CMTime) -> CMSampleBuffer?)? = nil,
        liveSuspensionProviderForTesting: (() -> Bool)?,
        installAppLifecycleObservers: Bool = false
    ) {
        self.init(
            isSupported: isSupported,
            nowNs: nowNs,
            playbackTime: playbackTime,
            renderer: renderer,
            frameSink: frameSink,
            sampleBufferFactory: sampleBufferFactory,
            installAppLifecycleObservers: installAppLifecycleObservers
        )
        self.liveSuspensionProviderForTesting = liveSuspensionProviderForTesting
    }
    #endif

    init(
        isSupported: Bool,
        nowNs: @escaping () -> UInt64,
        playbackTime: (() -> CMTime)? = nil,
        renderer: FloatingControlFrameRenderer = FloatingControlFrameRenderer(),
        frameSink: FloatingVideoFrameSink? = nil,
        sampleBufferFactory: ((FloatingFrameSpec, CMTime) -> CMSampleBuffer?)? = nil,
        installAppLifecycleObservers: Bool = false
    ) {
        self.isEnabled = false
        self.isPictureInPictureSupported = isSupported
        self.stateMachine = FloatingControlStateMachine(isSupported: isSupported)
        self.renderer = renderer
        self.nowNs = nowNs
        self.playbackTimeProvider = playbackTime
        let host = Self.makeHostView(controlTimebaseOut: &self.controlTimebase)
        self.hostView = host
        self.frameSink = frameSink ?? AVSampleBufferVideoRendererSink(videoRenderer: host.displayLayer.sampleBufferRenderer)
        self.sampleBufferFactory = sampleBufferFactory ?? { [renderer] spec, pts in
            renderer.makeSampleBuffer(for: spec, presentationTime: pts)
        }
        super.init()
        configureHostCallbacksAndObservers(host: host, includeAppLifecycle: installAppLifecycleObservers)
    }

    private static func makeHostView(controlTimebaseOut: inout CMTimebase?) -> FloatingControlLayerHostUIView {
        let host = FloatingControlLayerHostUIView(frame: .zero)
        let layer = host.displayLayer
        layer.videoGravity = .resizeAspect
        // Never add a display-sleep assertion from this status window.
        layer.preventsDisplaySleepDuringVideoPlayback = false
        layer.backgroundColor = UIColor(white: 0.08, alpha: 1.0).cgColor

        // Pure host-time monotonic clock — never CMAudioDeviceClock.
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        ) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1.0)
            layer.controlTimebase = timebase
            controlTimebaseOut = timebase
        }
        return host
    }

    private func configureHostCallbacksAndObservers(
        host: FloatingControlLayerHostUIView,
        includeAppLifecycle: Bool
    ) {
        host.onWindowAttachmentChanged = { [weak self] attached, hasNonZeroBounds in
            Task { @MainActor [weak self] in
                if attached {
                    self?.handleAttachedToWindow(hasNonZeroBounds: hasNonZeroBounds)
                } else {
                    self?.handleDetachedFromWindow()
                }
            }
        }
        host.onLayoutReady = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleLayoutReady()
            }
        }

        installRendererObservers(includeAppLifecycle: includeAppLifecycle)
        syncPublishedState()
    }

    deinit {
        levelThrottleTimer?.cancel()
        levelThrottleTimer = nil
        frameRetryTimer?.cancel()
        frameRetryTimer = nil
        unmuteArmTimeoutTimer?.cancel()
        unmuteArmTimeoutTimer = nil
        postOpenGuardTimer?.cancel()
        postOpenGuardTimer = nil
        playbackRangeRenewalTimer?.cancel()
        playbackRangeRenewalTimer = nil
        possibleObservation?.invalidate()
        activeObservation?.invalidate()
        suspendedObservation?.invalidate()
        for observer in rendererObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Single Domain Input & Host System Event Notifications

    /// Pushes confirmed state from the capture owner into the floating window.
    public func update(_ input: FloatingControlInput) {
        if stateMachine.pipLifecycle == .active {
            checkPlaybackRangeRenewal()
        }
        if !stateMachine.isRenderingVisible,
           let last = lastRenderedFrameSpec,
           last.displayState != FloatingFrameSpec.displayState(for: input) {
            frameSink.flush(removingDisplayedImage: true)
            lastRenderedFrameSpec = nil
            stateMachine.clearRenderedFrameCache()
        }
        let effects = stateMachine.applyConfirmedInput(input, nowNs: nowNs())
        execute(effects)
    }

    /// Updates app background visibility so decode/allocation retries stop while backgrounded
    /// with the floating window closed and resume cleanly when visible again.
    public func setAppInBackground(_ inBackground: Bool) {
        let effects = stateMachine.setAppInBackground(inBackground, nowNs: nowNs())
        if !stateMachine.isRenderingVisible {
            stopWaitingForRendererReadiness()
        }
        execute(effects)
    }

    /// Restores a persisted outstanding two-tap requirement before Start, always unarmed.
    public func restorePersistedTwoTapRequirement(_ required: Bool) {
        let effects = stateMachine.restorePersistedTwoTapRequirement(required)
        execute(effects)
    }

    /// Notifies the floating control that an audio interruption began.
    public func notifyAudioInterruptionBegan() {
        let ts = nowNs()
        let effects = stateMachine.handleAudioInterruptionBegan(nowNs: ts)
        emitCallback(kind: "interruptionBegan", action: effects.callbackAction ?? "two-tap required", monotonicNs: ts)
        execute(effects)
    }

    /// Notifies the floating control that an audio interruption ended.
    public func notifyAudioInterruptionEnded() {
        let ts = nowNs()
        let effects = stateMachine.handleAudioInterruptionEnded(nowNs: ts)
        emitCallback(kind: "interruptionEnded", action: effects.callbackAction ?? "two-tap required", monotonicNs: ts)
        execute(effects)
    }

    /// Notifies the floating control that system media services were reset.
    public func notifyMediaServicesReset() {
        let ts = nowNs()
        let effects = stateMachine.handleMediaServicesReset(nowNs: ts)
        emitCallback(kind: "mediaReset", action: effects.callbackAction ?? "two-tap required", monotonicNs: ts)
        execute(effects)
    }

    /// Notifies the floating control of an explicit external mute (e.g. app Mute button) so any
    /// armed two-tap unmute prompt is immediately disarmed.
    public func notifyExternalMute() {
        let effects = stateMachine.handleExternalMute(nowNs: nowNs())
        execute(effects)
    }

    /// Explicitly checks whether the finite 24-hour playback range is near or past expiry and renews
    /// it through `invalidatePlaybackState()`.
    public func checkPlaybackRangeRenewal() {
        let now = CMTimeMaximum(.zero, currentPlaybackTime)
        if let existing = activePlaybackTimeRange,
           CMTimeRangeContainsTime(existing, time: now),
           (existing.end - now).seconds > Self.playbackRangeRenewalLeadSeconds {
            return
        }
        let hadExisting = (activePlaybackTimeRange != nil)
        activePlaybackTimeRange = makeFinitePlaybackRange(startingAt: now)
        if hadExisting {
            emitCallback(kind: "rangeRenewed", action: "renewed 24h range", monotonicNs: nowNs())
            invalidatePiPPlaybackState()
        }
        if stateMachine.pipLifecycle == .active {
            schedulePlaybackRangeRenewalTimer(from: now)
        }
    }

    #if DEBUG
    /// Triggers a deterministic frame retry tick (internal for unit tests).
    func triggerFrameRetryForTesting() {
        cancelFrameRetryTimer()
        let effects = stateMachine.handleFrameRetryDue(nowNs: nowNs())
        execute(effects)
    }

    /// Triggers a deterministic 10-second arming expiry tick (internal for unit tests).
    func triggerUnmuteArmTimeoutForTesting() {
        cancelUnmuteArmTimeoutTimer()
        let ts = nowNs()
        let effects = stateMachine.handleUnmuteArmTimeoutFired(nowNs: ts)
        if let action = effects.callbackAction {
            emitCallback(kind: "armTimeout", action: action, monotonicNs: ts)
        }
        execute(effects)
    }

    /// Triggers a deterministic 1,500 ms post-open guard expiry tick (internal for unit tests).
    func triggerPostOpenGuardExpiredForTesting() {
        cancelPostOpenGuardTimer()
        let effects = stateMachine.handlePostOpenGuardExpired(nowNs: nowNs())
        execute(effects)
    }

    /// Simulates a KVO `isPictureInPictureSuspended` transition (internal for unit tests).
    func handlePiPSuspendedChangedForTesting(_ suspended: Bool) {
        simulatedSuspendedForTesting = suspended
        applySuspendedChange(suspended)
    }

    /// Simulates an asynchronous `didFailToDecodeNotification` callback (internal for unit tests).
    func simulateAsyncDecodeFailureForTesting() {
        handleAsynchronousDecodeFailure(kind: "decodeFailed")
    }

    /// Marks the next PiP start as user-initiated (internal for unit tests without a UIWindow).
    func noteUserInitiatedPiPStartForTesting() {
        stateMachine.noteUserInitiatedPiPStart(nowNs: nowNs())
    }

    /// Deterministic PiP lifecycle & playback test drivers that route through the exact
    /// same internal handlers as `AVPictureInPictureControllerDelegate` /
    /// `AVPictureInPictureSampleBufferPlaybackDelegate` without requiring AVKit hardware support.
    func simulatePiPWillStartForTesting(userInitiated: Bool = true) {
        if userInitiated {
            stateMachine.noteUserInitiatedPiPStart(nowNs: nowNs())
        }
        handlePiPWillStartInternal()
    }

    func simulatePiPDidStartForTesting() {
        handlePiPDidStartInternal()
    }

    func simulatePiPOpenForTesting(userInitiated: Bool = true) {
        simulatePiPWillStartForTesting(userInitiated: userInitiated)
        simulatePiPDidStartForTesting()
    }

    func simulatePiPFailedToStartForTesting(errorDescription: String) {
        handlePiPFailedToStartInternal(errorDescription: errorDescription)
    }

    func simulatePiPWillStopForTesting() {
        handlePiPWillStopInternal(liveSuspended: liveSuspensionStateWithoutController())
    }

    func simulatePiPDidStopForTesting() {
        handlePiPDidStopInternal(liveSuspended: liveSuspensionStateWithoutController())
    }

    func simulatePiPSetPlayingForTesting(_ playing: Bool) {
        handlePiPSetPlayingInternal(playing, liveSuspended: liveSuspensionStateWithoutController())
    }

    func simulateTimeRangeForPlaybackForTesting() -> CMTimeRange {
        timeRangeForPlaybackInternal()
    }

    nonisolated func simulateSuspensionObserverCallbackForTesting(_ observedSuspended: Bool) {
        if observedSuspended {
            recordPendingSuspensionOnset()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleSuspensionWithoutController()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.handleSuspensionWithoutController()
            }
        }
    }
    #endif

    // MARK: - Window Lifecycle Controls

    /// Opens the floating Picture-in-Picture window if enabled and currently possible.
    public func openFloatingWindow() {
        guard isEnabled, isPictureInPictureSupported else { return }
        ensurePiPControllerIfAttached()
        guard let pipController else { return }

        if frameSink.needsFlush || lastRenderedFrameSpec == nil {
            flushAndRedrawForOpen()
        }

        guard !pipController.isPictureInPictureActive else { return }
        if pipController.isPictureInPicturePossible {
            stateMachine.noteUserInitiatedPiPStart(nowNs: nowNs())
            pipController.startPictureInPicture()
        }
    }

    /// Closes the floating Picture-in-Picture window. Never stops capture.
    public func closeFloatingWindow() {
        guard let pipController, pipController.isPictureInPictureActive else { return }
        pipController.stopPictureInPicture()
    }

    // MARK: - Host View Window Attachment

    func handleAttachedToWindow(hasNonZeroBounds: Bool) {
        isLayerAttachedToWindow = true
        if hasNonZeroBounds {
            hasNonZeroLayout = true
        }
        guard isEnabled, isPictureInPictureSupported else { return }
        if hasNonZeroLayout {
            ensurePiPControllerIfAttached()
        }
        let redraw = stateMachine.forceRedraw(nowNs: nowNs())
        execute(redraw)
    }

    func handleLayoutReady() {
        hasNonZeroLayout = true
        guard isEnabled, isPictureInPictureSupported, isLayerAttachedToWindow else { return }
        ensurePiPControllerIfAttached()
        if lastRenderedFrameSpec == nil {
            let redraw = stateMachine.forceRedraw(nowNs: nowNs())
            execute(redraw)
        }
    }

    func handleDetachedFromWindow() {
        isLayerAttachedToWindow = false
        hasNonZeroLayout = false
    }

    /// Immediately completes any pending disable teardown (used only during app shutdown).
    func forceCompletePendingTeardown() {
        guard isAwaitingStopForDisable || pipController != nil || possibleObservation != nil || activeObservation != nil || suspendedObservation != nil else {
            return
        }
        finishPiPControllerTeardown(notifyDisableCompletion: false)
    }

    // MARK: - Internal Setup & Teardown

    private func applyEnabledChange() {
        let effects = stateMachine.setEnabled(
            isEnabled,
            isSupported: isPictureInPictureSupported,
            nowNs: nowNs()
        )
        execute(effects)

        if isEnabled {
            isAwaitingStopForDisable = false
            guard isPictureInPictureSupported else {
                syncPublishedState()
                return
            }
            if isLayerAttachedToWindow && hasNonZeroLayout {
                ensurePiPControllerIfAttached()
            }
        } else {
            teardownPiPController()
        }
        syncPublishedState()
    }

    private func ensurePiPControllerIfAttached() {
        guard isEnabled, isPictureInPictureSupported, isLayerAttachedToWindow else { return }

        if let existing = pipController {
            existing.requiresLinearPlayback = true
            existing.canStartPictureInPictureAutomaticallyFromInline = true
            isPictureInPicturePossible = existing.isPictureInPicturePossible
            return
        }

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        // Remove forward/backward 15 s skip buttons; keep only Play/Pause, Close, and Return to App.
        controller.requiresLinearPlayback = true
        // Start automatically when the user leaves the app (e.g. switches to Jump Desktop).
        controller.canStartPictureInPictureAutomaticallyFromInline = true

        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            let possible = ctrl.isPictureInPicturePossible
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.isPictureInPicturePossible = possible
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.isPictureInPicturePossible = possible
                }
            }
        }

        activeObservation = controller.observe(\.isPictureInPictureActive, options: [.initial, .new]) { [weak self] ctrl, _ in
            let active = ctrl.isPictureInPictureActive
            let apply: @MainActor () -> Void = { [weak self] in
                guard let self, self.pipController === ctrl else { return }
                if !active && (self.stateMachine.pipLifecycle == .active || self.stateMachine.pipLifecycle == .stopping || self.isAwaitingStopForDisable) {
                    self.reconcileSuspensionState(from: ctrl)
                    let ts = self.nowNs()
                    let effects = self.stateMachine.handlePiPDidStop()
                    _ = self.consumePendingSuspensionOnset()
                    self.cancelPlaybackRangeRenewalTimer()
                    self.emitCallback(kind: "didStop(kvo)", action: effects.callbackAction ?? "closed", monotonicNs: ts)
                    self.execute(effects)
                    if self.isAwaitingStopForDisable {
                        self.finishPiPControllerTeardown(notifyDisableCompletion: true)
                    }
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(apply)
            } else {
                Task { @MainActor in apply() }
            }
        }

        // Record suspension onset synchronously in a thread-safe flag on whichever
        // thread KVO fires, then reconcile on the main actor. Even if suspension begins and ends
        // before the main actor runs, the flag is consumed before Close restoration or Play.
        suspendedObservation = controller.observe(\.isPictureInPictureSuspended, options: [.initial, .new]) { [weak self] ctrl, change in
            let observedSuspended = change.newValue ?? ctrl.isPictureInPictureSuspended
            self?.handleSuspensionObserverCallback(observedSuspended, from: ctrl)
        }

        pipController = controller
        isPictureInPicturePossible = controller.isPictureInPicturePossible
        invalidatePiPPlaybackState()
    }

    /// KVO observer entry point for `isPictureInPictureSuspended`.
    /// Records suspension onset synchronously in a thread-safe flag on any thread before
    /// hopping to the main actor so a brief `true -> false` suspension cannot vanish.
    nonisolated func handleSuspensionObserverCallback(
        _ observedSuspended: Bool,
        from controller: AVPictureInPictureController
    ) {
        if observedSuspended {
            recordPendingSuspensionOnset()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleSuspensionKVO(from: controller)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.handleSuspensionKVO(from: controller)
            }
        }
    }

    private nonisolated func recordPendingSuspensionOnset() {
        pendingSuspensionOnsetLock.withLock { $0 = true }
    }

    @discardableResult
    private nonisolated func consumePendingSuspensionOnset() -> Bool {
        pendingSuspensionOnsetLock.withLock { flag in
            let observed = flag
            flag = false
            return observed
        }
    }

    private func handleSuspensionKVO(from controller: AVPictureInPictureController) {
        if let activeController = pipController, activeController !== controller {
            return
        }
        guard stateMachine.pipLifecycle == .active || stateMachine.pipLifecycle == .starting else {
            _ = consumePendingSuspensionOnset()
            return
        }
        reconcileSuspensionState(from: controller)
    }

    /// Reconcile any synchronously recorded suspension onset BEFORE processing `willStop` or
    /// `setPlaying` (Play/Pause), even if suspension has already ended.
    private func reconcileSuspensionState(from controller: AVPictureInPictureController) {
        reconcileSuspensionStateInternal(liveSuspended: liveSuspensionState(for: controller))
    }

    #if DEBUG
    private func handleSuspensionWithoutController() {
        guard stateMachine.pipLifecycle == .active || stateMachine.pipLifecycle == .starting else {
            _ = consumePendingSuspensionOnset()
            return
        }
        reconcileSuspensionStateInternal(liveSuspended: liveSuspensionStateWithoutController())
    }
    #endif

    private func reconcileSuspensionStateInternal(liveSuspended: Bool) {
        let hadPendingOnset = consumePendingSuspensionOnset()

        if hadPendingOnset && !stateMachine.isSuspended {
            applySuspendedChange(true)
        }
        if liveSuspended != stateMachine.isSuspended {
            applySuspendedChange(liveSuspended)
        }
    }

    private func liveSuspensionState(for controller: AVPictureInPictureController) -> Bool {
        #if DEBUG
        if let liveSuspensionProviderForTesting {
            return liveSuspensionProviderForTesting()
        }
        if let simulatedSuspendedForTesting {
            return simulatedSuspendedForTesting
        }
        #endif
        return controller.isPictureInPictureSuspended
    }

    #if DEBUG
    private func liveSuspensionStateWithoutController() -> Bool {
        if let liveSuspensionProviderForTesting {
            return liveSuspensionProviderForTesting()
        }
        if let simulatedSuspendedForTesting {
            return simulatedSuspendedForTesting
        }
        return false
    }
    #endif

    private func teardownPiPController() {
        cancelLevelThrottleTimer()
        cancelFrameRetryTimer()
        cancelUnmuteArmTimeoutTimer()
        cancelPostOpenGuardTimer()
        cancelPlaybackRangeRenewalTimer()
        stopWaitingForRendererReadiness()
        activePlaybackTimeRange = nil
        isPictureInPicturePossible = false
        lastRenderedFrameSpec = nil
        frameSink.flush(removingDisplayedImage: true)

        #if DEBUG
        let hasControllerToAwait = (pipController != nil)
            || stateMachine.pipLifecycle == .active
            || stateMachine.pipLifecycle == .starting
            || stateMachine.pipLifecycle == .stopping
        #else
        let hasControllerToAwait = (pipController != nil)
        #endif
        let windowIsOpenOrTransitioning = hasControllerToAwait && (
            (pipController?.isPictureInPictureActive == true)
            || stateMachine.pipLifecycle == .active
            || stateMachine.pipLifecycle == .starting
            || stateMachine.pipLifecycle == .stopping
        )

        if windowIsOpenOrTransitioning {
            // Keep delegate, playbackDelegate, and activeObservation alive until AVKit reports stop
            // so any Pause emitted during stop still reaches the runner. Play is already refused
            // because `stateMachine.isEnabled == false`.
            isAwaitingStopForDisable = true
            possibleObservation?.invalidate()
            possibleObservation = nil
            suspendedObservation?.invalidate()
            suspendedObservation = nil
            if let controller = pipController {
                controller.canStartPictureInPictureAutomaticallyFromInline = false
                if controller.isPictureInPictureActive {
                    controller.stopPictureInPicture()
                }
            }
            return
        }

        finishPiPControllerTeardown(notifyDisableCompletion: true)
    }

    private func finishPiPControllerTeardown(notifyDisableCompletion: Bool) {
        isAwaitingStopForDisable = false
        if let controller = pipController {
            controller.canStartPictureInPictureAutomaticallyFromInline = false
            controller.delegate = nil
        }
        possibleObservation?.invalidate()
        possibleObservation = nil
        activeObservation?.invalidate()
        activeObservation = nil
        suspendedObservation?.invalidate()
        suspendedObservation = nil
        pipController = nil
        activePlaybackTimeRange = nil
        isPictureInPicturePossible = false
        lastRenderedFrameSpec = nil
        #if DEBUG
        simulatedSuspendedForTesting = nil
        #endif
        _ = consumePendingSuspensionOnset()
        if stateMachine.pipLifecycle != .inactive {
            _ = stateMachine.handlePiPDidStop()
        }
        frameSink.flush(removingDisplayedImage: true)
        if notifyDisableCompletion {
            let completion = onDisableTeardownCompleted
            onDisableTeardownCompleted = nil
            completion?()
        }
    }

    private func installRendererObservers(includeAppLifecycle: Bool) {
        let center = NotificationCenter.default
        let videoRenderer = displayLayer.sampleBufferRenderer
        rendererObservers.append(center.addObserver(
            forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
            object: videoRenderer,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.displayLayer.sampleBufferRenderer.requiresFlushToResumeDecoding {
                    self.handleAsynchronousDecodeFailure(kind: "requiresFlush")
                }
            }
        })

        rendererObservers.append(center.addObserver(
            forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            object: videoRenderer,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleAsynchronousDecodeFailure(kind: "decodeFailed")
            }
        })

        if includeAppLifecycle {
            rendererObservers.append(center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.setAppInBackground(true)
                }
            })

            rendererObservers.append(center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.setAppInBackground(false)
                }
            })
        }
    }

    /// On asynchronous decode failure, clear the displayed image and BOTH rendered-frame
    /// caches, retain the latest confirmed spec, and schedule via the bounded retry path (stopping
    /// retries while backgrounded with the window closed).
    private func handleAsynchronousDecodeFailure(kind: String) {
        let ts = nowNs()
        frameSink.flush(removingDisplayedImage: true)
        lastRenderedFrameSpec = nil
        stopWaitingForRendererReadiness()
        let effects = stateMachine.handleAsynchronousDecodeFailure(nowNs: ts)
        if let action = effects.callbackAction {
            emitCallback(kind: kind, action: action, monotonicNs: ts)
        }
        execute(effects)
    }

    private func flushAndRedrawForOpen() {
        frameSink.flush(removingDisplayedImage: true)
        lastRenderedFrameSpec = nil
        stateMachine.clearRenderedFrameCache()
        guard isEnabled, isPictureInPictureSupported else { return }
        let effects = stateMachine.forceRedraw(nowNs: nowNs())
        execute(effects)
    }

    // MARK: - Effect Execution

    private func execute(_ effects: FloatingStateEffects) {
        if effects.cancelLevelTimer {
            cancelLevelThrottleTimer()
        }

        if let delayNs = effects.scheduleLevelTimerDelayNs {
            scheduleLevelThrottleTimer(delayNs: delayNs)
        }

        if effects.cancelFrameRetryTimer {
            cancelFrameRetryTimer()
        }

        if let delayNs = effects.scheduleFrameRetryDelayNs {
            scheduleFrameRetryTimer(delayNs: delayNs)
        }

        if effects.cancelUnmuteArmTimeoutTimer {
            cancelUnmuteArmTimeoutTimer()
        }

        if let delayNs = effects.scheduleUnmuteArmTimeoutDelayNs {
            scheduleUnmuteArmTimeoutTimer(delayNs: delayNs)
        }

        if effects.cancelPostOpenGuardTimer {
            cancelPostOpenGuardTimer()
        }

        if let delayNs = effects.schedulePostOpenGuardExpiryDelayNs {
            schedulePostOpenGuardTimer(delayNs: delayNs)
        }

        if effects.requestMediaDataWhenReady {
            startWaitingForRendererReadiness()
        }

        if let frameSpec = effects.renderFrame {
            enqueueFrame(frameSpec)
        }

        if let action = effects.muteAction {
            // Output requested mute without mutating confirmed state here.
            // The host will call `update(_:)` if and when capture confirms the change.
            if let onMuteAction {
                onMuteAction(action)
            } else {
                onRequestMuted?(action.requestedMuted)
            }
        } else if let requestedMuted = effects.requestMuted {
            // Output requested mute without mutating confirmed state here.
            // The host will call `update(_:)` if and when capture confirms the change.
            onRequestMuted?(requestedMuted)
        }

        if effects.invalidatePlaybackState {
            invalidatePiPPlaybackState()
        }

        syncPublishedState()
    }

    private func applySuspendedChange(_ suspended: Bool) {
        let wasSuspended = stateMachine.isSuspended
        let ts = nowNs()
        var effects = stateMachine.handlePiPSuspendedChanged(suspended, nowNs: ts)
        if suspended != wasSuspended, let action = effects.callbackAction {
            emitCallback(kind: "suspended(\(suspended))", action: action, monotonicNs: ts)
            onRequiresTwoTapUnmuteChanged?(true)
        }
        if suspended && !stateMachine.isRenderingVisible {
            stopWaitingForRendererReadiness()
        }
        if wasSuspended && !suspended {
            // If stale pre-suspension buffers left the renderer not ready, flush them cleanly.
            if !frameSink.isReadyForMoreMediaData {
                frameSink.flush(removingDisplayedImage: false)
            }
            // Notify status transition to `.open` BEFORE drawing so the host can push a fresh
            // live level immediately without drawing a stale pre-suspension frame first.
            let framesBeforeStatusSync = renderedFrameCount
            let fallbackFrame = effects.renderFrame
            effects.renderFrame = nil
            execute(effects)
            if renderedFrameCount == framesBeforeStatusSync, let fallbackFrame {
                enqueueFrame(fallbackFrame)
                syncPublishedState()
            }
            return
        }
        execute(effects)
    }

    private func enqueueFrame(_ spec: FloatingFrameSpec) {
        guard stateMachine.isRenderingVisible else {
            return
        }

        let isStateOrPromptChange = (lastRenderedFrameSpec != nil)
            && (lastRenderedFrameSpec?.displayState != spec.displayState
                || lastRenderedFrameSpec?.showTapAgainToUnmute != spec.showTapAgainToUnmute)

        // Check renderer readiness before allocating any pixel buffer.
        guard frameSink.isReadyForMoreMediaData else {
            var clearedDisplayedImage = false
            if isStateOrPromptChange {
                frameSink.flush(removingDisplayedImage: true)
                lastRenderedFrameSpec = nil
                clearedDisplayedImage = true
            }
            let deferEffects = stateMachine.handleFrameRenderDeferredNotReady(
                spec,
                clearedDisplayedImage: clearedDisplayedImage,
                nowNs: nowNs()
            )
            execute(deferEffects)
            return
        }

        if frameSink.needsFlush {
            frameSink.flush(removingDisplayedImage: true)
            lastRenderedFrameSpec = nil
            stateMachine.clearRenderedFrameCache()
        }

        let pts = currentPlaybackTime
        guard let sampleBuffer = sampleBufferFactory(spec, pts) else {
            // Clear obsolete displayed image if a state/prompt transition cannot be rendered.
            var clearedDisplayedImage = false
            if isStateOrPromptChange {
                frameSink.flush(removingDisplayedImage: true)
                lastRenderedFrameSpec = nil
                clearedDisplayedImage = true
            }
            let failEffects = stateMachine.handleFrameRenderFailed(
                spec,
                clearedDisplayedImage: clearedDisplayedImage,
                nowNs: nowNs()
            )
            execute(failEffects)
            return
        }

        frameSink.enqueue(sampleBuffer)

        if frameSink.isFailed {
            frameSink.flush(removingDisplayedImage: true)
            lastRenderedFrameSpec = nil
            let failEffects = stateMachine.handleAsynchronousDecodeFailure(nowNs: nowNs())
            execute(failEffects)
            return
        }

        // Commit rendered-frame cache ONLY AFTER successful enqueue.
        lastRenderedFrameSpec = spec
        renderedFrameCount += 1
        stopWaitingForRendererReadiness()
        let commitEffects = stateMachine.handleFrameEnqueued(spec, nowNs: nowNs())
        if commitEffects.cancelFrameRetryTimer {
            cancelFrameRetryTimer()
        }
    }

    private func startWaitingForRendererReadiness() {
        guard stateMachine.isRenderingVisible else { return }
        guard !isWaitingForRendererReadiness else { return }
        isWaitingForRendererReadiness = true
        frameSink.requestMediaDataWhenReady(on: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.frameSink.isReadyForMoreMediaData else { return }
                self.stopWaitingForRendererReadiness()
                self.cancelFrameRetryTimer()
                let effects = self.stateMachine.handleFrameRetryDue(nowNs: self.nowNs())
                self.execute(effects)
            }
        }
    }

    private func stopWaitingForRendererReadiness() {
        guard isWaitingForRendererReadiness else { return }
        isWaitingForRendererReadiness = false
        frameSink.stopRequestingMediaData()
    }

    private func scheduleLevelThrottleTimer(delayNs: UInt64) {
        cancelLevelThrottleTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let nanos = Int(min(delayNs, UInt64(Int.max)))
        timer.schedule(deadline: .now() + .nanoseconds(nanos), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelLevelThrottleTimer()
                let effects = self.stateMachine.handleLevelThrottleTimerFired(nowNs: self.nowNs())
                self.execute(effects)
            }
        }
        timer.resume()
        levelThrottleTimer = timer
    }

    private func cancelLevelThrottleTimer() {
        levelThrottleTimer?.cancel()
        levelThrottleTimer = nil
    }

    private func scheduleFrameRetryTimer(delayNs: UInt64) {
        cancelFrameRetryTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let nanos = Int(min(delayNs, UInt64(Int.max)))
        timer.schedule(deadline: .now() + .nanoseconds(nanos), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelFrameRetryTimer()
                let effects = self.stateMachine.handleFrameRetryDue(nowNs: self.nowNs())
                self.execute(effects)
            }
        }
        timer.resume()
        frameRetryTimer = timer
    }

    private func cancelFrameRetryTimer() {
        frameRetryTimer?.cancel()
        frameRetryTimer = nil
    }

    private func scheduleUnmuteArmTimeoutTimer(delayNs: UInt64) {
        cancelUnmuteArmTimeoutTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let nanos = Int(min(delayNs, UInt64(Int.max)))
        timer.schedule(deadline: .now() + .nanoseconds(nanos), leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelUnmuteArmTimeoutTimer()
                let ts = self.nowNs()
                let effects = self.stateMachine.handleUnmuteArmTimeoutFired(nowNs: ts)
                if let action = effects.callbackAction {
                    self.emitCallback(kind: "armTimeout", action: action, monotonicNs: ts)
                }
                self.execute(effects)
            }
        }
        timer.resume()
        unmuteArmTimeoutTimer = timer
    }

    private func cancelUnmuteArmTimeoutTimer() {
        unmuteArmTimeoutTimer?.cancel()
        unmuteArmTimeoutTimer = nil
    }

    private func schedulePostOpenGuardTimer(delayNs: UInt64) {
        cancelPostOpenGuardTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let nanos = Int(min(delayNs, UInt64(Int.max)))
        timer.schedule(deadline: .now() + .nanoseconds(nanos), leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelPostOpenGuardTimer()
                let effects = self.stateMachine.handlePostOpenGuardExpired(nowNs: self.nowNs())
                self.execute(effects)
            }
        }
        timer.resume()
        postOpenGuardTimer = timer
    }

    private func cancelPostOpenGuardTimer() {
        postOpenGuardTimer?.cancel()
        postOpenGuardTimer = nil
    }

    private func makeFinitePlaybackRange(startingAt start: CMTime) -> CMTimeRange {
        CMTimeRange(
            start: CMTimeMaximum(.zero, start),
            duration: CMTime(seconds: Self.playbackRangeDurationSeconds, preferredTimescale: 600)
        )
    }

    private func schedulePlaybackRangeRenewalTimer(from now: CMTime) {
        cancelPlaybackRangeRenewalTimer()
        guard let range = activePlaybackTimeRange else { return }
        let remaining = (range.end - now).seconds
        let fireAfter = max(1.0, remaining - Self.playbackRangeRenewalLeadSeconds)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + fireAfter, leeway: .seconds(60))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.checkPlaybackRangeRenewal()
            }
        }
        timer.resume()
        playbackRangeRenewalTimer = timer
    }

    private func cancelPlaybackRangeRenewalTimer() {
        playbackRangeRenewalTimer?.cancel()
        playbackRangeRenewalTimer = nil
    }

    private func invalidatePiPPlaybackState() {
        playbackStateInvalidationCount += 1
        pipController?.invalidatePlaybackState()
    }

    private func emitCallback(kind: String, action: String, monotonicNs: UInt64) {
        onCallback?(FloatingCallbackRecord(monotonicNs: monotonicNs, kind: kind, action: action))
    }

    private func syncPublishedState() {
        let previousStatus = windowStatus
        let previousRequiresTwoTap = requiresTwoTapUnmute
        windowStatus = stateMachine.windowStatus
        displayState = stateMachine.displayState
        isPlaybackPaused = stateMachine.isPlaybackPaused
        isUnmuteArmed = stateMachine.isUnmuteArmed
        requiresTwoTapUnmute = stateMachine.requiresTwoTapUnmute
        isAudioInterrupted = stateMachine.isAudioInterrupted
        playEligibility = stateMachine.playEligibility(nowNs: nowNs())
        if requiresTwoTapUnmute != previousRequiresTwoTap {
            onRequiresTwoTapUnmuteChanged?(requiresTwoTapUnmute)
        }
        if windowStatus != previousStatus {
            onWindowStatusChanged?(windowStatus)
        }
    }
    private func handlePiPWillStartInternal() {
        _ = consumePendingSuspensionOnset()
        let ts = nowNs()
        let effects = stateMachine.handlePiPWillStart(nowNs: ts)
        let origin = stateMachine.currentPiPStartWasSystemInitiated ? "system" : "user"
        emitCallback(kind: "willStart(\(origin))", action: effects.callbackAction ?? "starting", monotonicNs: ts)
        execute(effects)
    }

    private func handlePiPDidStartInternal() {
        let ts = nowNs()
        let origin = stateMachine.currentPiPStartWasSystemInitiated ? "system" : "user"
        let effects = stateMachine.handlePiPDidStart(nowNs: ts)
        emitCallback(kind: "didStart(\(origin))", action: effects.callbackAction ?? "open", monotonicNs: ts)
        if isAwaitingStopForDisable {
            cancelPostOpenGuardTimer()
            cancelPlaybackRangeRenewalTimer()
            syncPublishedState()
            pipController?.stopPictureInPicture()
            return
        }
        execute(effects)
        let now = CMTimeMaximum(.zero, currentPlaybackTime)
        if activePlaybackTimeRange == nil {
            activePlaybackTimeRange = makeFinitePlaybackRange(startingAt: now)
        }
        schedulePlaybackRangeRenewalTimer(from: now)
        if isEnabled && isPictureInPictureSupported {
            let redraw = stateMachine.forceRedraw(nowNs: nowNs())
            execute(redraw)
        }
    }

    private func handlePiPFailedToStartInternal(errorDescription: String) {
        let ts = nowNs()
        let effects = stateMachine.handlePiPFailedToStart(errorDescription: errorDescription)
        cancelPlaybackRangeRenewalTimer()
        emitCallback(kind: "failedToStart", action: effects.callbackAction ?? "failed", monotonicNs: ts)
        execute(effects)
        if isAwaitingStopForDisable {
            finishPiPControllerTeardown(notifyDisableCompletion: true)
        }
    }

    private func handlePiPWillStopInternal(liveSuspended: Bool) {
        // Reconcile actual suspension state synchronously before Close-restore logic.
        reconcileSuspensionStateInternal(liveSuspended: liveSuspended)
        let ts = nowNs()
        let effects = stateMachine.handlePiPWillStop(nowNs: ts)
        emitCallback(kind: "willStop", action: effects.callbackAction ?? "closing", monotonicNs: ts)
        execute(effects)
    }

    private func handlePiPDidStopInternal(liveSuspended: Bool) {
        if stateMachine.pipLifecycle == .active || stateMachine.pipLifecycle == .starting {
            reconcileSuspensionStateInternal(liveSuspended: liveSuspended)
        }
        #if DEBUG
        simulatedSuspendedForTesting = nil
        #endif
        _ = consumePendingSuspensionOnset()
        let ts = nowNs()
        let effects = stateMachine.handlePiPDidStop()
        cancelPlaybackRangeRenewalTimer()
        if !stateMachine.isRenderingVisible {
            stopWaitingForRendererReadiness()
        }
        emitCallback(kind: "didStop", action: effects.callbackAction ?? "closed", monotonicNs: ts)
        execute(effects)
        if isAwaitingStopForDisable {
            finishPiPControllerTeardown(notifyDisableCompletion: true)
        }
    }

    private func handlePiPSetPlayingInternal(_ playing: Bool, liveSuspended: Bool) {
        // Reconcile actual suspension state synchronously before Play/Pause handling.
        reconcileSuspensionStateInternal(liveSuspended: liveSuspended)
        let ts = nowNs()
        let effects = stateMachine.handlePiPSetPlaying(playing, nowNs: ts)
        emitCallback(
            kind: "setPlaying(\(playing))",
            action: effects.callbackAction ?? "ignored",
            monotonicNs: ts
        )
        execute(effects)
    }

    private func timeRangeForPlaybackInternal() -> CMTimeRange {
        // Finite 24-hour range always containing the current playback time, renewed before expiry
        // via `invalidatePlaybackState()`. Paired with `requiresLinearPlayback = true`, this shows
        // clean Play/Pause controls without skip buttons or a LIVE stop badge.
        let now = CMTimeMaximum(.zero, currentPlaybackTime)
        if let existing = activePlaybackTimeRange,
           CMTimeRangeContainsTime(existing, time: now),
           (existing.end - now).seconds > Self.playbackRangeRenewalLeadSeconds {
            return existing
        }
        let renewed = makeFinitePlaybackRange(startingAt: now)
        activePlaybackTimeRange = renewed
        if stateMachine.pipLifecycle == .active {
            schedulePlaybackRangeRenewalTimer(from: now)
        }
        return renewed
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension FloatingControlController: AVPictureInPictureControllerDelegate {
    public nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            handlePiPWillStartInternal()
        }
    }

    public nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            handlePiPDidStartInternal()
        }
    }

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            handlePiPFailedToStartInternal(errorDescription: message)
        }
    }

    public nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            handlePiPWillStopInternal(liveSuspended: liveSuspensionState(for: pictureInPictureController))
        }
    }

    public nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            handlePiPDidStopInternal(liveSuspended: liveSuspensionState(for: pictureInPictureController))
        }
    }

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            emitCallback(kind: "restoreUI", action: "confirmed restore", monotonicNs: nowNs())
            // Confirm restoration immediately so the system returns cleanly to the app screen
            // without stopping capture or changing mute.
            completionHandler(true)
        }
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension FloatingControlController: AVPictureInPictureSampleBufferPlaybackDelegate {
    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        MainActor.assumeIsolated {
            handlePiPSetPlayingInternal(playing, liveSuspended: liveSuspensionState(for: pictureInPictureController))
        }
    }

    public nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        MainActor.assumeIsolated {
            timeRangeForPlaybackInternal()
        }
    }

    public nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        MainActor.assumeIsolated {
            stateMachine.isPlaybackPaused
        }
    }

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        MainActor.assumeIsolated {
            let ts = nowNs()
            lastRenderSize = newRenderSize
            emitCallback(
                kind: "renderSize",
                action: "\(newRenderSize.width)x\(newRenderSize.height)",
                monotonicNs: ts
            )
            if frameSink.needsFlush {
                handleAsynchronousDecodeFailure(kind: "renderSizeFlush")
            } else if isEnabled && isPictureInPictureSupported {
                let effects = stateMachine.forceRedraw(nowNs: nowNs())
                execute(effects)
            }
        }
    }

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        // Skipping is disabled via `requiresLinearPlayback = true`; always complete immediately if invoked.
        completionHandler()
    }

    public nonisolated func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        // Never ask AVKit to prohibit background audio when the PiP window is stashed off to the side.
        false
    }
}
