// SPDX-License-Identifier: MIT

import MicLinkCore
import SwiftUI

/// Primary linked iPad/iPhone sender screen.
/// Uses stock SwiftUI `NavigationStack` and `Form` so it fits naturally beside other apps
/// in full screen, Split View, Slide Over, portrait, landscape, dark mode, large text, and on iPhone.
public struct LinkedSenderView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public let model: iPadSenderModel
    public let actions: LinkedSenderActions

    @State private var showRemoveConfirmation = false

    public init(model: iPadSenderModel, actions: LinkedSenderActions = .noop) {
        self.model = model
        self.actions = actions
    }

    public var body: some View {
        NavigationStack {
            Form {
                controlSection
                indicatorsSection
                pairedMacSection
                audioSettingsSection
                diagnosticsSection
            }
            .navigationTitle("SkyMic")
            .navigationBarTitleDisplayMode(horizontalSizeClass == .compact ? .inline : .large)
            .confirmationDialog(
                removeDialogTitle,
                isPresented: $showRemoveConfirmation,
                titleVisibility: .visible
            ) {
                Button("Remove Mac", role: .destructive) {
                    actions.onRemovePairedMac()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the saved pairing key on this device. You will need a new code from your Mac to pair again.")
            }
        }
    }

    private var removeDialogTitle: String {
        if let name = model.pairedMac?.name {
            return "Remove \(name)?"
        }
        return "Remove Paired Mac?"
    }

    // MARK: - Section 1: Status Summary, Guidance, Primary Controls & Input Level

    private var controlSection: some View {
        Section {
            statusHeaderRow

            if let banner = model.guidanceBanner {
                GuidanceBannerView(banner: banner) { action in
                    handleGuidanceAction(action)
                }
            }

            primaryButtonsRow
                .padding(.vertical, 4)
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }

            InputLevelView(model: model)
        }
    }

    private var statusHeaderRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    StatusPillView(text: model.primaryStatusBadge, tone: model.primaryStatusTone)
                    Text(model.primaryStatusTitle)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Text(model.primaryStatusTitle)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    StatusPillView(text: model.primaryStatusBadge, tone: model.primaryStatusTone)
                }
            }

            if model.guidanceBanner == nil, !model.primaryStatusSubtitle.isEmpty {
                Text(model.primaryStatusSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var primaryButtonsRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                startStopButton
                muteButton
            }
        } else {
            HStack(spacing: 10) {
                startStopButton
                muteButton
            }
        }
    }

    @ViewBuilder
    private var startStopButton: some View {
        if model.wanted {
            Button(role: .destructive) {
                actions.onStop()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill")
                    Text("Stop")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!model.canStop)
        } else {
            Button {
                actions.onStart()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                    Text("Start")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canStart)
        }
    }

    @ViewBuilder
    private var muteButton: some View {
        if model.muted {
            Button {
                actions.onToggleMute()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash.fill")
                    Text("Unmute")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
        } else {
            Button {
                actions.onToggleMute()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash")
                    Text("Mute")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Section 2: Five Separate Status Indicators

    private var indicatorsSection: some View {
        Section("Status") {
            IndicatorRowView(reading: model.microphoneIndicator)
            IndicatorRowView(reading: model.connectionIndicator)
            IndicatorRowView(reading: model.sendingIndicator, emphasizeLive: true)
            IndicatorRowView(reading: model.macOutputIndicator)
            NetworkQualityRowView(
                indicator: model.networkQualityIndicator,
                metrics: model.networkQuality,
                isActive: model.wanted
            )
        }
    }

    // MARK: - Section 3: Paired Mac

    private var pairedMacSection: some View {
        Section("Paired Mac") {
            if let mac = model.pairedMac {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(mac.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(mac.endpoint)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if mac.pendingMacConfirmation {
                            Text("Waiting for Mac confirmation")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)

                Button {
                    actions.onOpenPairing()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "link")
                        Text("Pair Different Mac…")
                    }
                }

                Button(role: .destructive) {
                    showRemoveConfirmation = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "trash")
                        Text("Remove")
                    }
                }
            } else if model.credentialMetadataUnavailable {
                Text("Could not read saved Mac from Keychain")
                    .foregroundStyle(.secondary)

                Button {
                    actions.onRetryCredentialLoad()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text("Retry Loading Paired Mac")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.vertical, 2)

                Button {
                    actions.onOpenPairing()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "link")
                        Text("Pair Mac…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(.vertical, 2)
            } else {
                Text("No paired Mac")
                    .foregroundStyle(.secondary)

                Button {
                    actions.onOpenPairing()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "link")
                        Text("Pair Mac…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Section 4: Audio Settings

    private var audioSettingsSection: some View {
        Section {
            if dynamicTypeSize.isAccessibilitySize || horizontalSizeClass == .compact {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Voice Processing")
                    voiceProcessingPicker
                }
                .padding(.vertical, 2)
            } else {
                LabeledContent("Voice Processing") {
                    voiceProcessingPicker
                        .frame(maxWidth: 180)
                }
            }

            Toggle(
                "Bluetooth Microphone",
                isOn: Binding(
                    get: { model.settings.bluetoothMic },
                    set: { actions.onToggleBluetoothMic($0) }
                )
            )
        } header: {
            Text("Audio")
        } footer: {
            Text("Voice Processing off captures directly without processing; on reduces echo with minimum ducking. Bluetooth Microphone is opt-in.")
        }
    }

    private var voiceProcessingPicker: some View {
        Picker(
            "Voice Processing",
            selection: Binding(
                get: { model.settings.voiceProcessing },
                set: { actions.onChangeVoiceProcessing($0) }
            )
        ) {
            Text("Off").tag(VoiceProcessing.off)
            Text("On").tag(VoiceProcessing.on)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    // MARK: - Section 5: Diagnostics (optional)

    @ViewBuilder
    private var diagnosticsSection: some View {
        if actions.onOpenDiagnostics != nil || actions.onOpenCaptureDiagnostics != nil {
            Section("Diagnostics") {
                if let onOpenDiagnostics = actions.onOpenDiagnostics {
                    Button {
                        onOpenDiagnostics()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform.path.ecg")
                            Text("Connection Diagnostics")
                        }
                    }
                }
                if let onOpenCaptureDiagnostics = actions.onOpenCaptureDiagnostics {
                    Button {
                        onOpenCaptureDiagnostics()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "mic.badge.plus")
                            Text("Capture Diagnostics")
                        }
                    }
                }
            }
        }
    }

    private func handleGuidanceAction(_ action: GuidanceAction) {
        switch action {
        case .openSettings:
            actions.onOpenSettings()
        case .pairMac, .pairAgain:
            actions.onOpenPairing()
        case .retryCredentialLoad:
            actions.onRetryCredentialLoad()
        case .dismissNotice:
            actions.onDismissNotice()
        }
    }
}

// MARK: - Indicator Rows

private struct IndicatorRowView: View {
    let reading: IndicatorReading
    var emphasizeLive: Bool = false

    var body: some View {
        LabeledContent(reading.label) {
            if emphasizeLive && reading.tone == .live {
                StatusPillView(text: reading.value, tone: .live)
            } else if reading.value == "—" {
                Text("—")
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    Circle()
                        .fill(reading.tone.foregroundColor)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(reading.value)
                        .foregroundStyle(valueColor)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var valueColor: Color {
        switch reading.tone {
        case .critical:
            return .red
        case .warning, .caution:
            return .orange
        case .live:
            return .primary
        case .active:
            return .accentColor
        case .neutral:
            return .secondary
        }
    }
}

private struct NetworkQualityRowView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let indicator: IndicatorReading
    let metrics: NetworkQualityMetrics
    let isActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            IndicatorRowView(reading: indicator)

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    metricPair(
                        title: "Round Trip",
                        value: isActive ? metrics.formattedRoundTrip : "—",
                        elevated: isActive && metrics.isRoundTripElevated
                    )
                    metricPair(
                        title: "Loss",
                        value: isActive ? metrics.formattedPacketLoss : "—",
                        elevated: isActive && metrics.isPacketLossElevated
                    )
                }
            } else {
                HStack(spacing: 16) {
                    metricPair(
                        title: "Round Trip",
                        value: isActive ? metrics.formattedRoundTrip : "—",
                        elevated: isActive && metrics.isRoundTripElevated
                    )
                    Spacer(minLength: 8)
                    metricPair(
                        title: "Loss",
                        value: isActive ? metrics.formattedPacketLoss : "—",
                        elevated: isActive && metrics.isPacketLossElevated
                    )
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func metricPair(title: String, value: String, elevated: Bool) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(value == "—" ? Color.secondary : (elevated ? Color.orange : Color.primary))
        }
        .accessibilityElement(children: .combine)
    }
}
