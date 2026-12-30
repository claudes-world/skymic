// SPDX-License-Identifier: MIT

import MicLinkCore
import SwiftUI

/// Tracks the explicit mute request (`targetMuted`, `captureEpoch`, `muteOrder`, `wasRunning`)
/// captured strictly from the rendered button's immutable state at press time (or at activation
/// without a press for VoiceOver/keyboard). Never reads or inverts live mutable state at release.
@MainActor
public final class MuteButtonPressTracker {
    private var capturedRequest: MuteButtonRequest?
    private var pressToken: UInt64 = 0

    public init() {}

    #if DEBUG
    public var capturedTargetForTesting: Bool? {
        capturedRequest?.targetMuted
    }

    public var capturedRequestForTesting: MuteButtonRequest? {
        capturedRequest
    }
    #endif

    @discardableResult
    public func beginPress(renderedRequest: MuteButtonRequest) -> MuteButtonRequest {
        pressToken &+= 1
        capturedRequest = renderedRequest
        return renderedRequest
    }

    public func activate(renderedRequest: MuteButtonRequest) -> MuteButtonRequest {
        pressToken &+= 1
        let request = capturedRequest ?? renderedRequest
        capturedRequest = nil
        return request
    }

    public func cancelPress() {
        pressToken &+= 1
        capturedRequest = nil
    }

    public func endPressDeferred() {
        let token = pressToken
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pressToken == token else { return }
            self.capturedRequest = nil
        }
    }
}

/// Immutable binding captured when the Mute/Unmute button is rendered.
/// Both press observation and press-less activation (VoiceOver, keyboard) commit the exact
/// `MuteButtonRequest` captured from the rendered button state and never read live model fields at release.
public struct RenderedMuteButtonBinding {
    public let renderedMuted: Bool
    public let targetMuted: Bool
    public let renderedRequest: MuteButtonRequest
    public let isEnabled: Bool
    public let disabledReason: String?
    public let title: String
    public let systemImage: String
    public let handlePressChanged: @MainActor (Bool) -> Void
    public let activate: @MainActor () -> Void

    public init(
        renderedMuted: Bool,
        captureEpoch: UInt64 = 0,
        muteOrder: UInt64 = 0,
        wasRunning: Bool = false,
        isEnabled: Bool = true,
        disabledReason: String? = nil,
        tracker: MuteButtonPressTracker,
        setMute: @escaping @MainActor (MuteButtonRequest) -> Void
    ) {
        let target = !renderedMuted
        let request = MuteButtonRequest(
            targetMuted: target,
            captureEpoch: captureEpoch,
            muteOrder: muteOrder,
            wasRunning: wasRunning
        )
        self.renderedMuted = renderedMuted
        self.targetMuted = target
        self.renderedRequest = request
        self.isEnabled = isEnabled
        self.disabledReason = disabledReason
        self.title = renderedMuted ? "Unmute" : "Mute"
        self.systemImage = renderedMuted ? "mic.slash.fill" : "mic.slash"
        self.handlePressChanged = { isPressed in
            if isPressed {
                guard isEnabled else { return }
                tracker.beginPress(renderedRequest: request)
            } else {
                tracker.endPressDeferred()
            }
        }
        self.activate = {
            let explicitRequest = tracker.activate(renderedRequest: request)
            setMute(explicitRequest)
        }
    }
}

struct PressCapturingMuteButtonStyle: ButtonStyle {
    let isProminent: Bool
    let tint: Color?
    var isEnabled: Bool = true
    let onPressChanged: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        let effectiveColor = tint ?? .accentColor
        let foreground: Color = isEnabled
            ? (isProminent ? Color.white : effectiveColor)
            : Color.secondary
        let background: Color = isEnabled
            ? (isProminent
                ? effectiveColor.opacity(configuration.isPressed ? 0.78 : 1.0)
                : effectiveColor.opacity(configuration.isPressed ? 0.28 : 0.15))
            : Color.secondary.opacity(0.14)
        configuration.label
            .font(.body)
            .padding(.vertical, 7)
            .padding(.horizontal, 12)
            .foregroundStyle(foreground)
            .background(
                Capsule(style: .continuous)
                    .fill(background)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.88 : 1.0) : 0.72)
            .onChange(of: configuration.isPressed) { _, isPressed in
                onPressChanged(isPressed)
            }
    }
}

/// Primary linked iPad/iPhone sender screen.
/// Uses stock SwiftUI `NavigationStack` and `Form` so it fits naturally beside other apps
/// in full screen, Split View, Slide Over, portrait, landscape, dark mode, large text, and on iPhone.
public struct LinkedSenderView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public let model: iPadSenderModel
    public let actions: LinkedSenderActions
    public let floatingHostView: (() -> AnyView)?

    @State private var showRemoveConfirmation = false
    @State private var mutePressTracker = MuteButtonPressTracker()

    public init(
        model: iPadSenderModel,
        actions: LinkedSenderActions = .noop,
        floatingHostView: (() -> AnyView)? = nil
    ) {
        self.model = model
        self.actions = actions
        self.floatingHostView = floatingHostView
    }

    @MainActor
    public static func makeMuteButtonBinding(
        model: iPadSenderModel,
        tracker: MuteButtonPressTracker,
        onSetMute: @escaping @MainActor (MuteButtonRequest) -> Void
    ) -> RenderedMuteButtonBinding {
        RenderedMuteButtonBinding(
            renderedMuted: model.muted,
            captureEpoch: model.captureEpoch,
            muteOrder: model.muteOrder,
            wasRunning: model.wanted,
            isEnabled: model.canToggleMuteInApp,
            disabledReason: model.unmuteDisabledReason,
            tracker: tracker,
            setMute: onSetMute
        )
    }

    public var body: some View {
        NavigationStack {
            Form {
                controlSection
                floatingControlSection
                indicatorsSection
                pairedMacSection
                audioSettingsSection
                diagnosticsSection
            }
            .navigationTitle("SkyMic")
            .navigationBarTitleDisplayMode(horizontalSizeClass == .compact ? .inline : .large)
            .safeAreaInset(edge: .bottom) {
                if model.floatingControl.isEnabled && model.floatingControl.isSupported,
                   let floatingHostView
                {
                    floatingControlDockBar(hostView: floatingHostView())
                }
            }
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

            if let disabledReason = model.unmuteDisabledReason {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "pause.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text("Unmute unavailable: \(disabledReason)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }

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

    private var muteButton: some View {
        let muteBinding = Self.makeMuteButtonBinding(
            model: model,
            tracker: mutePressTracker,
            onSetMute: actions.onSetMute
        )
        return Button(action: muteBinding.activate) {
            HStack(spacing: 6) {
                Image(systemName: muteBinding.systemImage)
                Text(muteBinding.title)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(
            PressCapturingMuteButtonStyle(
                isProminent: muteBinding.renderedMuted,
                tint: muteBinding.renderedMuted ? .orange : nil,
                isEnabled: muteBinding.isEnabled,
                onPressChanged: muteBinding.handlePressChanged
            )
        )
        .disabled(!muteBinding.isEnabled)
        .accessibilityLabel(
            muteBinding.isEnabled
                ? muteBinding.title
                : "\(muteBinding.title) — \(muteBinding.disabledReason ?? "Unavailable")"
        )
        .accessibilityHint(muteBinding.disabledReason ?? "")
    }

    // MARK: - Section 1b: Optional Floating Control (Picture in Picture)

    private var floatingControlSection: some View {
        let fc = model.floatingControl
        return Section {
            Toggle(
                "Floating Control",
                isOn: Binding(
                    get: { fc.isEnabled },
                    set: { actions.onSetFloatingControlEnabled($0) }
                )
            )
            .accessibilityIdentifier("floatingControlToggle")

            if fc.isEnabled {
                LabeledContent("Window") {
                    Text(fc.statusText)
                        .foregroundStyle(floatingWindowStatusColor(fc.statusTone))
                        .multilineTextAlignment(.trailing)
                }

                if fc.isSupported {
                    Button {
                        if fc.isWindowOpen {
                            actions.onCloseFloatingWindow()
                        } else {
                            actions.onOpenFloatingWindow()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: fc.isWindowOpen ? "pip.exit" : "pip.enter")
                            Text(fc.isWindowOpen ? "Close Floating Window" : "Open Floating Window")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!fc.isWindowOpen && !fc.isPictureInPicturePossible)
                    .accessibilityIdentifier(
                        fc.isWindowOpen
                            ? "closeFloatingWindowButton"
                            : "openFloatingWindowButton"
                    )
                }
            }
        } header: {
            Text("Floating Control")
        } footer: {
            Text(fc.footerText)
        }
    }

    private func floatingControlDockBar(hostView: AnyView) -> some View {
        let fc = model.floatingControl
        let isCompact = (horizontalSizeClass == .compact)
        let previewWidth: CGFloat = isCompact ? 180 : 240
        let previewHeight: CGFloat = isCompact ? 60 : 80

        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: isCompact ? 12 : 16) {
                hostView
                    .frame(width: previewWidth, height: previewHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.separator, lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 6) {
                    Text("Floating Window")
                        .font(.subheadline.weight(.semibold))
                    Text(fc.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button {
                        if fc.isWindowOpen {
                            actions.onCloseFloatingWindow()
                        } else {
                            actions.onOpenFloatingWindow()
                        }
                    } label: {
                        Label(
                            fc.isWindowOpen ? "Close" : "Open",
                            systemImage: fc.isWindowOpen ? "pip.exit" : "pip.enter"
                        )
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!fc.isWindowOpen && !fc.isPictureInPicturePossible)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }

    private func floatingWindowStatusColor(_ tone: FloatingControlStatusTone) -> Color {
        switch tone {
        case .open:
            return .green
        case .suspended:
            return .orange
        case .unavailable:
            return .red
        case .neutral:
            return .secondary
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
