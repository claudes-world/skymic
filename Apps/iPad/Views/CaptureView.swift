// SPDX-License-Identifier: MIT

import MicLinkCore
import SwiftUI

struct CaptureView: View {
    @Bindable var viewModel: CaptureViewModel
    @State private var showDetails: Bool = false
    @State private var mutePressTracker = MuteButtonPressTracker()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        formatter.dateStyle = .none
        return formatter
    }()

    var body: some View {
        NavigationStack {
            Form {
                microphoneSection
                audioSettingsSection
                resultsSection
            }
            .navigationTitle("SkyMic")
        }
    }

    private var microphoneSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    Text(viewModel.statusText)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.trailing)
                }
            }

            LabeledContent("Elapsed Time") {
                Text(viewModel.formattedElapsedTime)
                    .monospacedDigit()
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Input Level")
                    Spacer()
                    Text(viewModel.formattedLevelDBFS)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                ProgressView(value: viewModel.normalizedLevel)
                    .tint(viewModel.muted ? .orange : .accentColor)
            }
            .padding(.vertical, 2)

            HStack(spacing: 12) {
                Button {
                    viewModel.start()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                        Text("Start")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canStart)

                Button(role: .destructive) {
                    viewModel.stop()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.fill")
                        Text("Stop")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!viewModel.isSessionActive)

                let binding = RenderedMuteButtonBinding(
                    renderedMuted: viewModel.muted,
                    tracker: mutePressTracker,
                    setMute: { viewModel.setMute($0.targetMuted) }
                )
                Button(action: binding.activate) {
                    HStack(spacing: 6) {
                        Image(systemName: binding.systemImage)
                        Text(binding.title)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(
                    PressCapturingMuteButtonStyle(
                        isProminent: binding.renderedMuted,
                        tint: binding.renderedMuted ? .orange : nil,
                        onPressChanged: binding.handlePressChanged
                    )
                )
                .disabled(!viewModel.isSessionActive || viewModel.hasPendingForegroundStart)
            }
            .padding(.vertical, 4)
        } header: {
            Text("Microphone")
        } footer: {
            if let footerText = microphoneFooterText {
                Text(footerText)
            }
        }
    }

    private var microphoneFooterText: String? {
        if let notice = viewModel.startupNotice, !notice.isEmpty {
            return notice
        }
        if viewModel.captureState == .running && !viewModel.muted && viewModel.displayedSnapshot.silentInput.isFaultActive {
            let duration = viewModel.displayedSnapshot.silentInput.formattedDuration(
                viewModel.displayedSnapshot.silentInput.currentExactZeroRunSeconds
            )
            return "Fault: Audio callbacks are arriving, but all input samples are exact zero (\(duration))."
        }
        if viewModel.muted && viewModel.isSessionActive {
            return "Microphone capture stays active while muted so unmuting is immediate. Silence is delivered while the microphone indicator remains on."
        }
        switch viewModel.captureState {
        case .recovering:
            return "Restarting microphone capture after a gap or route change."
        case .needsForeground:
            return "Recording was refused in the background and will resume automatically when SkyMic becomes active."
        case .needsUserStart:
            return "The system audio service restarted. Tap Start to begin microphone capture again."
        case .permissionDenied:
            return "Microphone access is turned off. Allow access for SkyMic in Settings, then tap Start."
        case .noInputAvailable:
            return "No microphone input is currently available. Connect or enable a microphone."
        case .microphoneCoveredOrMuted:
            return "The microphone is muted or covered by the device or accessory."
        case .hardwareFailure:
            return "Capture stopped after a hardware error. Tap Start to try again."
        default:
            return nil
        }
    }

    private var audioSettingsSection: some View {
        Section {
            LabeledContent("Voice Processing") {
                Picker("Voice Processing", selection: $viewModel.voiceProcessing) {
                    Text("Off").tag(VoiceProcessing.off)
                    Text("On").tag(VoiceProcessing.on)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 200)
            }
        } header: {
            Text("Audio Session")
        } footer: {
            Text("Off captures directly without processing; On enables voice processing with minimum ducking.")
        }
    }

    private var resultsSection: some View {
        let verdict = viewModel.verdict
        let snap = viewModel.displayedSnapshot

        return Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: verdictIcon(verdict.kind))
                    .foregroundStyle(verdictColor(verdict.kind))
                    .imageScale(.medium)
                Text(verdict.summary)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(verdictColor(verdict.kind))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)

            if let persistenceError = viewModel.lastPersistenceError ?? snap.lastPersistenceError,
               !persistenceError.isEmpty {
                Text("Could not save results: \(persistenceError)")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            LabeledContent("Longest Time in Background") {
                Text(snap.formattedVerdictBackgroundTime())
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }

            LabeledContent("Longest Gap") {
                Text(snap.formattedVerdictLongestGap())
                    .monospacedDigit()
                    .foregroundStyle(
                        snap.verdictHasGapFault(isActive: viewModel.isSessionActive) ? .red : .primary
                    )
            }

            LabeledContent("Gaps Over 1 Second") {
                Text("\(snap.verdictGapsOverOneSecond)")
                    .monospacedDigit()
                    .foregroundStyle(snap.verdictGapsOverOneSecond > 0 ? .red : .primary)
            }

            LabeledContent("Silent Microphone Time") {
                Text(snap.formattedVerdictSilentInputSummary())
                    .monospacedDigit()
                    .foregroundStyle(snap.verdictHasSilentInputFault ? .red : .primary)
                    .multilineTextAlignment(.trailing)
            }

            DisclosureGroup("Details", isExpanded: $showDetails) {
                detailsContent(snap)
            }

            Button {
                viewModel.copyResults()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: viewModel.copiedRecently ? "checkmark" : "doc.on.doc")
                    Text(viewModel.copiedRecently ? "Copied Results" : "Copy Results")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        } header: {
            Text("Results")
        }
    }

    @ViewBuilder
    private func detailsContent(_ snap: CaptureDiagnosticsSnapshot) -> some View {
        LabeledContent("Total Session Duration") {
            Text(snap.formattedElapsedTime())
                .monospacedDigit()
        }

        LabeledContent("Rendered Audio Duration") {
            Text(snap.formattedRenderedAudioDuration())
                .monospacedDigit()
        }

        if snap.mutedDurationSeconds > 0 || snap.wasMutedDuringSession {
            LabeledContent("Muted Time") {
                Text(CaptureDiagnosticsSnapshot.formatClockDuration(snap.mutedDurationSeconds))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }

        LabeledContent("Startup Latency") {
            Text(snap.formattedStartupLatency())
                .monospacedDigit()
        }

        LabeledContent("Since Last Callback") {
            Text(snap.formattedTimeSinceLastCallback())
                .monospacedDigit()
        }

        if let verdictBG = snap.verdictBackgroundInterval {
            LabeledContent("Background Interval") {
                let bgMuteText = verdictBG.mutedDurationSeconds > 0
                    ? " · \(CaptureDiagnosticsSnapshot.formatClockDuration(verdictBG.mutedDurationSeconds)) muted"
                    : ""
                let bgFaultText = verdictBG.hasSilentInputFault ? " · Silent fault" : ""
                Text("\(verdictBG.callbackCount) cb · \(CaptureDiagnosticsSnapshot.formatClockDuration(verdictBG.renderedAudioSeconds)) audio\(bgMuteText) · \(verdictBG.gapsOverOneSecond) gaps > 1 s\(bgFaultText)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
            }
        }

        LabeledContent("Session Longest Gap") {
            Text(snap.formattedLongestGap())
                .monospacedDigit()
                .foregroundStyle(snap.longestGapSeconds > GapStatistics.defaultGapThresholdSeconds ? .red : .secondary)
        }

        LabeledContent("Session Gaps Over 1 Second") {
            Text("\(snap.gapsOverOneSecond)")
                .monospacedDigit()
                .foregroundStyle(snap.gapsOverOneSecond > 0 ? .red : .secondary)
        }

        LabeledContent("Session Silent Microphone Time") {
            Text(snap.silentInput.formattedSummary())
                .monospacedDigit()
                .foregroundStyle(snap.silentInput.hasFault ? .red : .secondary)
                .multilineTextAlignment(.trailing)
        }

        LabeledContent("Background Transitions") {
            Text("\(snap.backgroundEvents.count)")
                .monospacedDigit()
        }

        LabeledContent("Audio Callbacks") {
            Text("\(snap.callbackCount)")
                .monospacedDigit()
        }

        LabeledContent("Callback Sizes") {
            Text(snap.formattedCallbackSizes())
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }

        LabeledContent("Render Errors") {
            if let lastErr = snap.lastRenderError, snap.renderErrorCount > 0 {
                Text("\(snap.renderErrorCount) (OSStatus \(lastErr))")
                    .monospacedDigit()
                    .foregroundStyle(.orange)
            } else {
                Text("0")
                    .monospacedDigit()
            }
        }

        LabeledContent("Oversized Buffers") {
            if let rejected = snap.lastRejectedFrameCount, snap.oversizedBufferCount > 0 {
                Text("\(snap.oversizedBufferCount) (last \(rejected) fr)")
                    .monospacedDigit()
                    .foregroundStyle(.orange)
            } else {
                Text("0")
                    .monospacedDigit()
            }
        }

        if let diag = snap.audioUnitDiagnostics {
            if let effMax = diag.effectiveMaxFramesPerSlice {
                LabeledContent("Max Frames / Slice") {
                    Text("\(effMax)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            if diag.useVoiceProcessing {
                LabeledContent("VPIO Silent Output") {
                    Text(diag.silentOutputSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("VPIO Ducking") {
                    Text(diag.duckingSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }

        LabeledContent("Session Voice Processing") {
            Text("\(snap.voiceProcessingSetting.rawValue.capitalized) (active: \(snap.voiceProcessingActive ? "On" : "Off"))")
                .foregroundStyle(.secondary)
        }

        LabeledContent("Restarts") {
            Text("\(snap.restartCount) (retries \(snap.scheduledRetryCount), recovered \(snap.successfulRecoveryCount))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }

        LabeledContent("Media Service Resets") {
            Text("\(snap.mediaResetCount)")
                .monospacedDigit()
        }

        LabeledContent("Category Guard") {
            Text("\(snap.categoryGuardCount) drift · \(snap.categoryRepairSuccessCount) repaired · \(snap.categoryRepairFailureCount) failed")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(snap.categoryRepairFailureCount > 0 ? .red : .secondary)
                .multilineTextAlignment(.trailing)
        }

        LabeledContent("Other Audio Playing") {
            Text(snap.formattedOtherAudioSummary(isRunning: viewModel.isSessionActive))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }

        if let session = snap.latestSession {
            LabeledContent("Category / Mode") {
                Text("\(session.category) · \(session.mode)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            LabeledContent("Session Options") {
                Text(session.formattedOptions)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            LabeledContent("Input / Output") {
                Text("\(session.inputPort) → \(session.outputPort)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            LabeledContent("Format / Buffer") {
                Text("\(session.formattedSampleRate) · \(session.channelCount) ch · \(session.formattedBufferDuration)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
            }
        }

        LabeledContent("Route Log Entries") {
            Text("\(snap.sessionHistory.count)")
                .monospacedDigit()
        }

        if let checkpoint = snap.lastUpdatedAt {
            LabeledContent("Last Checkpoint") {
                Text(Self.timeFormatter.string(from: checkpoint))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }

        if let lastCallback = snap.lastConfirmedCallbackAt {
            LabeledContent("Last Callback") {
                Text(Self.timeFormatter.string(from: lastCallback))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }

        LabeledContent("Interruptions") {
            Text(snap.interruptions.isEmpty ? "None" : "\(snap.interruptions.count)")
                .monospacedDigit()
        }

        ForEach(snap.interruptions) { event in
            HStack(alignment: .firstTextBaseline) {
                Text(Self.timeFormatter.string(from: event.timestamp))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(event.reason)
                    .font(.footnote)
            }
        }

        if let lastErr = snap.lastActivationError, !lastErr.isEmpty {
            LabeledContent("Last Error") {
                Text(lastErr)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private func verdictIcon(_ kind: CaptureVerdictKind) -> String {
        switch kind {
        case .noRun:
            return "info.circle"
        case .incomplete:
            return "exclamationmark.circle.fill"
        case .passed:
            return "checkmark.circle.fill"
        case .tooShort:
            return "clock"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    private func verdictColor(_ kind: CaptureVerdictKind) -> Color {
        switch kind {
        case .noRun:
            return .secondary
        case .incomplete:
            return .orange
        case .passed:
            return .green
        case .tooShort:
            return .secondary
        case .failed:
            return .red
        }
    }

    private var statusColor: Color {
        switch viewModel.captureState {
        case .off:
            return .secondary
        case .starting:
            return .yellow
        case .recovering:
            return .orange
        case .running:
            if !viewModel.muted && viewModel.displayedSnapshot.silentInput.isFaultActive {
                return .red
            }
            return viewModel.muted ? .orange : .green
        case .interrupted, .needsForeground, .needsUserStart, .microphoneCoveredOrMuted:
            return .orange
        case .permissionDenied, .noInputAvailable, .hardwareFailure:
            return .red
        }
    }
}

#Preview("Ready") {
    CaptureView(viewModel: CaptureViewModel(previewSnapshot: CaptureDiagnosticsSnapshot()))
}

#Preview("Completed Run") {
    let start = Date(timeIntervalSince1970: 1_767_100_000)
    let session = AudioSessionSnapshot(
        timestamp: start,
        trigger: "Activation",
        category: "playAndRecord",
        mode: "default",
        options: ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"],
        inputPort: "iPad Microphone (builtInMic)",
        outputPort: "Speaker (builtInSpeaker)",
        sampleRate: 48_000,
        ioBufferDurationSeconds: 512.0 / 48_000.0,
        channelCount: 1
    )
    let sample = CaptureDiagnosticsSnapshot(
        startedAt: start,
        endedAt: start.addingTimeInterval(1845),
        lastUpdatedAt: start.addingTimeInterval(1845),
        lastConfirmedCallbackAt: start.addingTimeInterval(1844.99),
        elapsedSeconds: 1845,
        renderedAudioSeconds: 1844.9,
        startupLatencySeconds: 0.032,
        timeSinceLastCallbackSeconds: 0.011,
        wasActiveOnSave: false,
        endedBySystem: false,
        captureState: .off,
        muted: false,
        voiceProcessingSetting: .off,
        voiceProcessingActive: false,
        audioUnitDiagnostics: AudioUnitDiagnostics(
            useVoiceProcessing: false,
            outputBusEnabled: false,
            silentOutputConfigured: false,
            silentOutputCallbackCount: 0,
            requestedMaxFramesPerSlice: 8192,
            maxFramesPerSliceSetStatus: 0,
            effectiveMaxFramesPerSlice: 4096
        ),
        format: PCMFormat(sampleRate: 48_000, channels: 1),
        callbackCount: 172_968,
        longestGapSeconds: 0.0142,
        gapsOverOneSecond: 0,
        callbackSizeSpread: CallbackSizeSpread(
            minFrames: 512,
            maxFrames: 512,
            lastFrames: 512,
            totalFrames: 172_968 * 512,
            callbackCount: 172_968,
            buckets: [CallbackSizeBucket(frames: 512, sampleRateHz: 48_000, count: 172_968)]
        ),
        silentInput: SilentInputStatistics(),
        backgroundEvents: [
            BackgroundTransitionEvent(
                timestamp: start.addingTimeInterval(15),
                monotonicOffsetSeconds: 15,
                kind: .enteredBackground,
                callbackCount: 1406,
                renderedAudioSeconds: 15.0
            ),
            BackgroundTransitionEvent(
                timestamp: start.addingTimeInterval(1830),
                monotonicOffsetSeconds: 1830,
                kind: .returnedToForeground,
                callbackCount: 171_562,
                renderedAudioSeconds: 1830.0
            ),
        ],
        backgroundIntervals: [
            BackgroundIntervalRecord(
                startedAt: start.addingTimeInterval(15),
                endedAt: start.addingTimeInterval(1830),
                startMonotonicOffsetSeconds: 15,
                endMonotonicOffsetSeconds: 1830,
                durationSeconds: 1815,
                startCallbackCount: 1406,
                endCallbackCount: 171_562,
                callbackCount: 170_156,
                renderedAudioSeconds: 1815.0,
                longestGapSeconds: 0.0142,
                gapsOverOneSecond: 0
            ),
        ],
        latestSession: session,
        sessionHistory: [session],
        otherAudioPlayingNow: false,
        otherAudioEverPlaying: true,
        otherAudioSampledPlayingCount: 1840,
        otherAudioSampleCount: 1845,
        otherAudioExpectedSampleCount: 1845,
        otherAudioMissingIntervalCount: 0,
        otherAudioLongestObservedAbsenceSeconds: 3.0,
        otherAudioLongestSamplingGapSeconds: 1.0
    )
    return CaptureView(viewModel: CaptureViewModel(previewSnapshot: sample))
}
