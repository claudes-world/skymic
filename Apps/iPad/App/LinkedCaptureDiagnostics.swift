// SPDX-License-Identifier: MIT

import Foundation
import MicCapture
import MicLinkCore
import Observation
import SwiftUI
import UIKit

/// Narrow asynchronous capture-diagnostics source protocol so `LinkedCaptureDiagnosticsObserver`
/// never synchronously enters the capture queue on MainActor and can be tested with a suspended
/// backend.
protocol CaptureDiagnosticsReadingSource: AnyObject, Sendable {
    func readDiagnosticsAsync(_ completion: @escaping @Sendable (CaptureLiveDiagnosticsReading) -> Void)
    func setDiagnosticsCallbacksAsync(
        onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)?,
        onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)?
    )
}

extension MicrophoneCapture: CaptureDiagnosticsReadingSource {}

private struct CaptureDiagnosticsDelivery: Sendable {
    let settings: CaptureSettings
    let machineCaptureState: CaptureState
    let muted: Bool
    let reading: CaptureLiveDiagnosticsReading
    let runningCaptureUnits: Int
    let maxRunningCaptureUnits: Int
}

/// Strictly read-only, in-memory, asynchronous capture diagnostics observer bound to the single
/// linked `MicrophoneCapture` instance. Never starts/stops capture, never owns a second audio
/// session, never writes files to disk, and never synchronously blocks the MainActor
/// behind capture-queue hardware operations.
@MainActor
@Observable
final class LinkedCaptureDiagnosticsObserver {
    private(set) var captureState: CaptureState = .off
    private(set) var muted: Bool = false
    private(set) var levelDBFS: Float = -120.0
    private(set) var inputDescription: String = "Microphone"
    private(set) var snapshot: CaptureDiagnosticsSnapshot = CaptureDiagnosticsSnapshot()
    private(set) var runningCaptureUnits: Int = 0
    private(set) var maxRunningCaptureUnits: Int = 0
    private(set) var copiedRecently: Bool = false
    private(set) var lastAppliedGeneration: UInt64 = 0

    @ObservationIgnored private let source: any CaptureDiagnosticsReadingSource
    @ObservationIgnored private var coalescer: LatestSnapshotCoalescer<CaptureDiagnosticsDelivery>!
    @ObservationIgnored private var isSessionWantedCached: Bool = false
    @ObservationIgnored private var isDetached: Bool = false
    @ObservationIgnored private var requestInFlight: Bool = false
    @ObservationIgnored private var pendingRequest: (settings: CaptureSettings, state: CaptureState, muted: Bool)?
    @ObservationIgnored private var nextGeneration: UInt64 = 0
    @ObservationIgnored private var interruptions: [InterruptionEvent] = []
    @ObservationIgnored private var sessionHistory: [AudioSessionSnapshot] = []
    @ObservationIgnored private var copyFeedbackTask: Task<Void, Never>?

    init(capture: any CaptureDiagnosticsReadingSource) {
        self.source = capture
        self.coalescer = LatestSnapshotCoalescer<CaptureDiagnosticsDelivery> { [weak self] delivery in
            self?.applyDelivery(delivery)
        }
        capture.setDiagnosticsCallbacksAsync(
            onInterruption: { [weak self] event in
                guard let self, !self.isDetached else { return }
                self.interruptions.append(event)
                if self.interruptions.count > 100 {
                    self.interruptions.removeFirst(self.interruptions.count - 100)
                }
            },
            onSessionSnapshot: { [weak self] snap in
                guard let self, !self.isDetached else { return }
                self.sessionHistory.append(snap)
                if self.sessionHistory.count > 100 {
                    self.sessionHistory.removeFirst(self.sessionHistory.count - 100)
                }
            }
        )
    }

    deinit {
        copyFeedbackTask?.cancel()
        coalescer?.stop()
    }

    /// Strictly non-blocking detach safe to call while the capture queue is blocked on hardware work.
    func detach() {
        guard !isDetached else { return }
        isDetached = true
        pendingRequest = nil
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        coalescer?.stop()
        source.setDiagnosticsCallbacksAsync(onInterruption: nil, onSessionSnapshot: nil)
    }

    var isSessionActive: Bool {
        switch captureState {
        case .starting, .recovering, .running, .interrupted, .microphoneCoveredOrMuted:
            return true
        case .needsForeground, .noInputAvailable:
            return isSessionWantedCached
        case .off, .permissionDenied, .needsUserStart, .hardwareFailure:
            return false
        }
    }

    var statusText: String {
        CaptureDiagnosticsSnapshot.stateDescription(captureState, muted: muted)
    }

    var normalizedLevel: Double {
        guard isSessionActive, captureState == .running else { return 0 }
        let clamped = max(-60.0, min(0.0, Double(levelDBFS)))
        return (clamped + 60.0) / 60.0
    }

    var formattedLevelDBFS: String {
        guard isSessionActive, captureState == .running else { return "—" }
        if levelDBFS <= -100 { return "Silent" }
        return String(format: "%.0f dB", levelDBFS)
    }

    var verdict: CaptureVerdict {
        snapshot.verdict(isActive: isSessionActive)
    }

    /// Non-blocking refresh: immediately reflects lightweight machine state and dispatches one
    /// asynchronous snapshot read on the capture queue, coalescing bursts while a read is in flight.
    func refresh(settings: CaptureSettings, machineCaptureState: CaptureState, muted: Bool) {
        guard !isDetached else { return }
        self.captureState = machineCaptureState
        self.muted = muted
        if machineCaptureState != .running {
            self.levelDBFS = -120.0
        }

        if requestInFlight {
            pendingRequest = (settings, machineCaptureState, muted)
            return
        }
        dispatchRead(settings: settings, machineCaptureState: machineCaptureState, muted: muted)
    }

    private func dispatchRead(settings: CaptureSettings, machineCaptureState: CaptureState, muted: Bool) {
        requestInFlight = true
        nextGeneration &+= 1
        let gen = nextGeneration
        let coalescerRef = self.coalescer!

        source.readDiagnosticsAsync { [weak self] reading in
            #if DEBUG
            let counters = MicrophoneCapture.resourceCounters()
            let running = counters.runningCaptureUnits
            let maxRunning = counters.maxRunningCaptureUnits
            #else
            let running = (machineCaptureState == .running) ? 1 : 0
            let maxRunning = running
            #endif

            let delivery = CaptureDiagnosticsDelivery(
                settings: settings,
                machineCaptureState: machineCaptureState,
                muted: muted,
                reading: reading,
                runningCaptureUnits: running,
                maxRunningCaptureUnits: maxRunning
            )
            coalescerRef.publish(generation: gen, snapshot: delivery)

            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.requestInFlight = false
                    guard !self.isDetached, let queued = self.pendingRequest else { return }
                    self.pendingRequest = nil
                    self.dispatchRead(
                        settings: queued.settings,
                        machineCaptureState: queued.state,
                        muted: queued.muted
                    )
                }
            }
        }
    }

    private func applyDelivery(_ delivery: CaptureDiagnosticsDelivery) {
        guard !isDetached else { return }
        lastAppliedGeneration &+= 1
        let reading = delivery.reading
        let machineCaptureState = delivery.machineCaptureState
        let muted = delivery.muted
        let settings = delivery.settings

        self.captureState = machineCaptureState
        self.muted = muted
        self.isSessionWantedCached = reading.isSessionWanted
        self.levelDBFS = (machineCaptureState == .running) ? reading.levelDBFS : -120.0
        self.inputDescription = reading.currentInputDescription
        self.runningCaptureUnits = delivery.runningCaptureUnits
        self.maxRunningCaptureUnits = max(self.maxRunningCaptureUnits, delivery.maxRunningCaptureUnits)

        let metrics = reading.metrics
        let elapsed: Double
        if let startNs = metrics.sessionStartNs, metrics.nowNs >= startNs {
            elapsed = Double(metrics.nowNs - startNs) / 1_000_000_000.0
        } else {
            elapsed = 0
        }

        var next = CaptureDiagnosticsSnapshot(
            startedAt: metrics.sessionStartNs != nil ? Date().addingTimeInterval(-elapsed) : nil,
            endedAt: isSessionActive ? nil : (metrics.sessionStartNs != nil ? Date() : nil),
            lastUpdatedAt: Date(),
            lastConfirmedCallbackAt: metrics.lastCallbackNs != nil ? Date().addingTimeInterval(-(metrics.timeSinceLastCallbackSeconds ?? 0)) : nil,
            elapsedSeconds: elapsed,
            renderedAudioSeconds: metrics.renderedAudioSeconds,
            startupLatencySeconds: metrics.startupLatencySeconds,
            timeSinceLastCallbackSeconds: metrics.timeSinceLastCallbackSeconds,
            wasActiveOnSave: isSessionActive,
            endedBySystem: false,
            captureState: machineCaptureState,
            muted: muted,
            wasMutedDuringSession: muted || metrics.mutedAudioSeconds > 0,
            mutedDurationSeconds: metrics.mutedAudioSeconds,
            voiceProcessingSetting: settings.voiceProcessing,
            voiceProcessingActive: reading.voiceProcessingActive,
            voiceProcessingSilentOutputRender: reading.voiceProcessingSilentOutputRender,
            audioUnitDiagnostics: reading.audioUnitDiagnostics,
            format: reading.format,
            callbackCount: metrics.callbackCount,
            longestGapSeconds: metrics.longestGapSeconds,
            gapsOverOneSecond: metrics.gapsOverOneSecond,
            callbackSizeSpread: metrics.callbackSizeSpread,
            silentInput: metrics.silentInput,
            renderErrorCount: metrics.renderErrorCount,
            lastRenderError: metrics.lastRenderError,
            oversizedBufferCount: metrics.oversizedBufferCount,
            lastRejectedFrameCount: metrics.lastRejectedFrameCount,
            interruptions: interruptions,
            latestSession: reading.latestSessionSnapshot,
            sessionHistory: sessionHistory,
            otherAudioPlayingNow: reading.isOtherAudioPlaying
        )
        next.restartCount = reading.restartCount
        next.scheduledRetryCount = reading.scheduledRetryCount
        next.cancelledRetryCount = reading.cancelledRetryCount
        next.successfulRecoveryCount = reading.successfulRecoveryCount
        next.mediaResetCount = reading.mediaResetCount
        next.categoryGuardCount = reading.categoryGuardCount
        next.categoryRepairSuccessCount = reading.categoryRepairSuccessCount
        next.categoryRepairFailureCount = reading.categoryRepairFailureCount
        next.categoryRepairSuppressedCount = reading.categoryRepairSuppressedCount
        next.lastCategoryRepairError = reading.lastCategoryRepairError
        next.preferredInputGuardSuppressedCount = reading.preferredInputGuardSuppressedCount
        next.lastActivationError = reading.lastActivationError
        self.snapshot = next
    }

    func copyResults() {
        UIPasteboard.general.string = snapshot.formattedReport()
        copiedRecently = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.copiedRecently = false
        }
    }
}

/// Strictly read-only Capture Diagnostics sheet for the linked iPad app.
/// Displays live in-memory metrics from the single linked `MicrophoneCapture` instance
/// with no independent Start/Stop controls and no file writes.
struct LinkedCaptureDiagnosticsView: View {
    @Bindable var observer: LinkedCaptureDiagnosticsObserver
    let onRefresh: () -> Void
    let onDone: () -> Void

    @State private var showDetails: Bool = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Status") {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 10, height: 10)
                            Text(observer.statusText)
                                .multilineTextAlignment(.trailing)
                        }
                    }

                    LabeledContent("Input Source") {
                        Text(observer.inputDescription)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }

                    LabeledContent("Elapsed Time") {
                        Text(observer.snapshot.formattedElapsedTime())
                            .monospacedDigit()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Input Level")
                            Spacer()
                            Text(observer.formattedLevelDBFS)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        ProgressView(value: observer.normalizedLevel)
                            .tint(observer.muted ? .orange : .accentColor)
                    }
                    .padding(.vertical, 2)

                    LabeledContent("Active Capture Units") {
                        Text("\(observer.runningCaptureUnits) (max \(observer.maxRunningCaptureUnits))")
                            .monospacedDigit()
                            .foregroundStyle(observer.maxRunningCaptureUnits > 1 ? .red : .secondary)
                    }
                } header: {
                    Text("Linked Microphone")
                } footer: {
                    Text("Read-only in-memory diagnostics for the linked sender. Use Start and Stop on the main screen. Nothing is written to disk.")
                }

                Section {
                    LabeledContent("Longest Gap") {
                        Text(observer.snapshot.formattedLongestGap())
                            .monospacedDigit()
                    }
                    LabeledContent("Gaps Over 1 Second") {
                        Text("\(observer.snapshot.gapsOverOneSecond)")
                            .monospacedDigit()
                    }
                    LabeledContent("Audio Callbacks") {
                        Text("\(observer.snapshot.callbackCount)")
                            .monospacedDigit()
                    }
                    LabeledContent("Render Errors") {
                        Text("\(observer.snapshot.renderErrorCount)")
                            .monospacedDigit()
                    }

                    DisclosureGroup("Details", isExpanded: $showDetails) {
                        LabeledContent("Rendered Audio") {
                            Text(observer.snapshot.formattedRenderedAudioDuration())
                                .monospacedDigit()
                        }
                        LabeledContent("Startup Latency") {
                            Text(observer.snapshot.formattedStartupLatency())
                                .monospacedDigit()
                        }
                        LabeledContent("Callback Sizes") {
                            Text(observer.snapshot.formattedCallbackSizes())
                                .monospacedDigit()
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("Voice Processing") {
                            Text("\(observer.snapshot.voiceProcessingSetting.rawValue.capitalized) (active: \(observer.snapshot.voiceProcessingActive ? "On" : "Off"))")
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("Restarts") {
                            Text("\(observer.snapshot.restartCount)")
                                .monospacedDigit()
                        }
                        LabeledContent("Media Service Resets") {
                            Text("\(observer.snapshot.mediaResetCount)")
                                .monospacedDigit()
                        }
                        if let session = observer.snapshot.latestSession {
                            LabeledContent("Category / Mode") {
                                Text("\(session.category) · \(session.mode)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            LabeledContent("Format / Buffer") {
                                Text("\(session.formattedSampleRate) · \(session.channelCount) ch · \(session.formattedBufferDuration)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }

                    Button {
                        onRefresh()
                        observer.copyResults()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: observer.copiedRecently ? "checkmark" : "doc.on.doc")
                            Text(observer.copiedRecently ? "Copied Results" : "Copy Results")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } header: {
                    Text("In-Memory Metrics")
                }
            }
            .navigationTitle("Capture Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        onDone()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")
                }
            }
        }
    }

    private var statusColor: Color {
        switch observer.captureState {
        case .off: return .secondary
        case .starting: return .yellow
        case .recovering: return .orange
        case .running: return observer.muted ? .orange : .green
        case .interrupted, .needsForeground, .needsUserStart, .microphoneCoveredOrMuted: return .orange
        case .permissionDenied, .noInputAvailable, .hardwareFailure: return .red
        }
    }
}
