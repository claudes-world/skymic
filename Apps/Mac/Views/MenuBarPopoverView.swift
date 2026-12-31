// SPDX-License-Identifier: GPL-3.0-only

import MicLinkCore
import SwiftUI

private struct UsesOffscreenControlFallbacksKey: EnvironmentKey {
    static let defaultValue = false
}

public extension EnvironmentValues {
    /// Set by offscreen `ImageRenderer` capture harnesses where AppKit-backed controls
    /// (`.toggleStyle(.switch)` and `.buttonStyle(.link)`) cannot be drawn directly.
    /// Live app scenes leave this `false` so standard macOS controls are always used.
    var usesOffscreenControlFallbacks: Bool {
        get { self[UsesOffscreenControlFallbacksKey.self] }
        set { self[UsesOffscreenControlFallbacksKey.self] = newValue }
    }
}

/// Primary macOS menu bar popover displaying receiver state, audio level, link metrics,
/// BlackHole 2ch output status, paired device management, permission guidance, and Quit.
/// Contains no mute control (mute belongs exclusively to the iPad sender).
public struct MenuBarPopoverView: View {
    @Environment(\.usesOffscreenControlFallbacks) private var usesOffscreenControlFallbacks

    public let model: MacReceiverModel
    public let actions: MacReceiverActions

    public struct FooterMenuItem: Sendable {
        public let title: String
        public let trailingSymbol: String?
        public let shortcutText: String?
        public let accessibilityIdentifier: String?
        public let isQuit: Bool
        public let action: @MainActor () -> Void
    }

    public init(model: MacReceiverModel, actions: MacReceiverActions = .noop) {
        self.model = model
        self.actions = actions
    }

    public var showsUninstallMenuItem: Bool {
        actions.onUninstall != nil
    }

    public var footerMenuItems: [FooterMenuItem] {
        var items: [FooterMenuItem] = []
        if let onOpenDiagnostics = actions.onOpenDiagnostics {
            items.append(FooterMenuItem(
                title: "Diagnostics…",
                trailingSymbol: "waveform.path.ecg",
                shortcutText: nil,
                accessibilityIdentifier: nil,
                isQuit: false,
                action: onOpenDiagnostics
            ))
        }
        if let onOpenAbout = actions.onOpenAbout {
            items.append(FooterMenuItem(
                title: "About SkyMic…",
                trailingSymbol: "info.circle",
                shortcutText: nil,
                accessibilityIdentifier: nil,
                isQuit: false,
                action: onOpenAbout
            ))
        }
        if let onUninstall = actions.onUninstall {
            items.append(FooterMenuItem(
                title: MacUninstallerCopy.menuItemTitle,
                trailingSymbol: "trash",
                shortcutText: nil,
                accessibilityIdentifier: "skymic-uninstall-menu-item",
                isQuit: false,
                action: onUninstall
            ))
        }
        items.append(FooterMenuItem(
            title: "Quit SkyMic",
            trailingSymbol: nil,
            shortcutText: "⌘Q",
            accessibilityIdentifier: nil,
            isQuit: true,
            action: actions.onQuit
        ))
        return items
    }

    public var body: some View {
        ZStack {
            Rectangle()
                .fill(.regularMaterial)

            VStack(alignment: .leading, spacing: 11) {
                headerSection
                bannerSection
                telemetryCard
                pairedDeviceSection
                footerSection
            }
            .padding(14)
        }
        .frame(width: 332)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusIconBadge(state: model.iconState, tone: model.statusTone)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    Text("SkyMic")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    statusPill
                }

                Text(model.connectionStateTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if let subtitle = model.connectionStateSubtitle {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                }
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(model.statusTone.foregroundColor)
                .frame(width: 6.5, height: 6.5)
            Text(model.statusBadgeText)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(model.statusTone == .neutral ? .secondary : model.statusTone.foregroundColor)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule(style: .continuous)
                .fill(model.statusTone.badgeBackground)
        )
    }

    // MARK: - Contextual Banners

    @ViewBuilder
    private var bannerSection: some View {
        if model.microphonePermission == .needsExplanation {
            permissionExplanationBanner
        } else if model.microphonePermission == .denied {
            permissionDeniedBanner
        }

        if !model.asleep {
            switch model.listener {
            case .unavailable(let detail):
                alertBanner(
                    icon: "network.slash",
                    title: "Tailscale Required",
                    body: detail.isEmpty
                        ? "Tailscale is not connected on this Mac. Rechecking automatically."
                        : "\(detail) Connect Tailscale to accept connections. Rechecking automatically.",
                    tone: .critical
                )
            case .portInUse(let port):
                alertBanner(
                    icon: "exclamationmark.triangle.fill",
                    title: "Listener Port Conflict",
                    body: "Another app is using TCP port \(port) on Tailscale. Close the other app or choose another port.",
                    tone: .critical
                )
            case .stopped, .listening:
                EmptyView()
            }

            switch model.output {
            case .deviceMissing:
                alertBanner(
                    icon: "speaker.slash.fill",
                    title: "Install \(model.outputDeviceName)",
                    body: "\(model.outputDeviceName) was not found. Audio is not sent to any other device, and your default audio devices are unchanged.",
                    tone: .critical
                )
            case .failed(let detail):
                alertBanner(
                    icon: "exclamationmark.triangle.fill",
                    title: "\(model.outputDeviceName) Output Error",
                    body: detail,
                    tone: .critical
                )
            case .stopped, .starting, .running:
                EmptyView()
            }

            if let versionNotice = model.versionMismatchNotice {
                alertBanner(
                    icon: "arrow.down.circle.fill",
                    title: "Update SkyMic",
                    body: versionNotice,
                    tone: .critical
                )
            }

            if let violationNotice = model.boundaryViolationNotice {
                alertBanner(
                    icon: "lock.shield.fill",
                    title: "Connection Left Tailscale",
                    body: violationNotice,
                    tone: .critical
                )
            }

            if let restartNotice = model.routeRestartNotice, !restartNotice.isEmpty {
                alertBanner(
                    icon: "exclamationmark.triangle.fill",
                    title: "Audio Stalled",
                    body: restartNotice,
                    tone: .warning
                )
            }

            if let credentialError = model.credentialErrorMessage, !credentialError.isEmpty {
                credentialErrorBanner(message: credentialError)
            }
        }
    }

    private func credentialErrorBanner(message: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "key.slash.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(StatusTone.warning.foregroundColor)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Keychain Unavailable")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            HStack {
                Button("Retry") {
                    actions.onRetryCredentialLoad()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(StatusTone.warning.bannerBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    private var permissionExplanationBanner: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "mic.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("Microphone Access for \(model.outputDeviceName)")
                    .font(.system(size: 12, weight: .semibold))
            }

            Text("SkyMic only plays your iPhone or iPad's audio into \(model.outputDeviceName) and never listens to your Mac's microphone. Because \(model.outputDeviceName) also has an input, macOS asks for microphone permission before SkyMic can open it.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Continue…") {
                    actions.onRequestMicrophoneAccess()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Spacer()
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(StatusTone.active.bannerBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    private var permissionDeniedBanner: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text("Microphone Access Denied")
                    .font(.system(size: 12, weight: .semibold))
            }

            Text("Because \(model.outputDeviceName) includes an input, enable SkyMic in System Settings → Privacy & Security → Microphone if audio output is blocked.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Open System Settings") {
                    actions.onOpenMicrophoneSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(StatusTone.warning.bannerBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    private func alertBanner(icon: String, title: String, body: String, tone: StatusTone) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tone.foregroundColor)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(body)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tone.bannerBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    // MARK: - Audio Level, Network Metrics & Routing Card

    private var telemetryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            AudioLevelMeterView(
                levelDBFS: model.telemetry.levelDBFS,
                isLive: model.showsLiveAudioLevel,
                inactiveLabel: inactiveLevelLabel
            )

            Divider()

            HStack(spacing: 0) {
                metricColumn(
                    label: "Round Trip",
                    value: model.telemetry.formattedRoundTrip,
                    elevated: model.telemetry.isRoundTripElevated
                )
                verticalDivider
                metricColumn(
                    label: "Jitter",
                    value: model.telemetry.formattedJitter,
                    elevated: model.telemetry.isJitterElevated
                )
                verticalDivider
                metricColumn(
                    label: "Loss",
                    value: model.telemetry.formattedPacketLoss,
                    elevated: model.telemetry.isPacketLossElevated
                )
            }

            Divider()

            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    Text("Output")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(model.outputDeviceName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.outputTone.foregroundColor)
                            .frame(width: 6, height: 6)
                        Text(model.outputStatusLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(
                                model.outputTone == .critical
                                    ? Color.red
                                    : .secondary
                            )
                    }
                }

                HStack(spacing: 6) {
                    Text("Tailscale")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(model.listenerSummaryText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(
                            model.listenerTone == .critical
                                ? Color.red
                                : .secondary
                        )
                }
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .quaternarySystemFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    private var inactiveLevelLabel: String? {
        if model.asleep {
            return "—"
        }
        if model.isOutputProblem {
            return "No Output"
        }
        switch model.connection {
        case .receiving(senderMuted: true):
            return model.muteStateUnknown ? "Mute unknown" : "Muted on Device"
        case .paused:
            if model.muteStateUnknown {
                return "Mute unknown"
            }
            return model.muteControl.isMuted ? "Muted on Device" : "Silent"
        case .stalled:
            return "Silent"
        case .idle, .answering, .verifying, .receiving(senderMuted: false):
            return "—"
        }
    }

    private var verticalDivider: some View {
        Divider()
            .frame(height: 26)
    }

    private func metricColumn(label: String, value: String, elevated: Bool) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(
                    value == "—"
                        ? .secondary
                        : (elevated ? Color.orange : .primary)
                )
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Paired Device

    private var pairedDeviceSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Paired Device")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if model.pairedDevice != nil {
                    pairNewDeviceButton
                }
            }

            if let device = model.pairedDevice {
                HStack(spacing: 9) {
                    Image(systemName: device.name.localizedCaseInsensitiveContains("iPhone") ? "iphone" : (device.name.localizedCaseInsensitiveContains("iPad") ? "ipad" : "ipad.and.iphone"))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(device.name)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(deviceSubtitle(for: device))
                            .font(.system(size: 10.5, design: device.remoteAddress == nil ? .default : .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    Button(role: .destructive) {
                        actions.onRemovePairedDevice()
                    } label: {
                        Text("Remove")
                            .foregroundStyle(Color.red)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .quaternarySystemFill))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(.separator, lineWidth: 0.75)
                )
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "ipad.and.iphone")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .frame(width: 22)

                    Text(model.credentialErrorMessage == nil ? "No paired device" : "Saved device unavailable")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button("Pair Device…") {
                        actions.onOpenPairing()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!model.canStartPairing)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .quaternarySystemFill))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(.separator, lineWidth: 0.75)
                )
            }
        }
    }

    @ViewBuilder
    private var pairNewDeviceButton: some View {
        if usesOffscreenControlFallbacks {
            Button {
                actions.onOpenPairing()
            } label: {
                Text("Pair New Device…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(model.canStartPairing ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!model.canStartPairing)
        } else {
            Button("Pair New Device…") {
                actions.onOpenPairing()
            }
            .buttonStyle(.link)
            .controlSize(.small)
            .disabled(!model.canStartPairing)
        }
    }

    private func deviceSubtitle(for device: PairedDeviceSummary) -> String {
        if device.hasPendingReplacement {
            return "Replacement pairing pending"
        }
        if let address = device.remoteAddress, !address.isEmpty, model.hasCommittedLink || model.connection == .answering {
            return address
        }
        return "Paired over Tailscale"
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: 8) {
            Divider()

            HStack {
                Text("Show island")
                    .font(.system(size: 12.5))
                Spacer()
                showIslandToggle
            }

            HStack {
                Text("Launch at Login")
                    .font(.system(size: 12.5))
                Spacer()
                launchAtLoginToggle
            }

            ForEach(Array(footerMenuItems.enumerated()), id: \.offset) { _, item in
                Divider()
                footerButton(for: item)
            }
        }
    }

    @ViewBuilder
    private func footerButton(for item: FooterMenuItem) -> some View {
        let baseButton = Button {
            item.action()
        } label: {
            HStack {
                Text(item.title)
                    .font(.system(size: 12.5))
                Spacer()
                if let symbol = item.trailingSymbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                } else if let shortcut = item.shortcutText {
                    Text(shortcut)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if item.isQuit {
            baseButton.keyboardShortcut("q", modifiers: .command)
        } else if let identifier = item.accessibilityIdentifier {
            baseButton.accessibilityIdentifier(identifier)
        } else {
            baseButton
        }
    }

    @ViewBuilder
    private var showIslandToggle: some View {
        let toggle = Toggle(
            "Show island",
            isOn: Binding(
                get: { model.showIsland },
                set: { actions.onToggleShowIsland($0) }
            )
        )
        .labelsHidden()

        if usesOffscreenControlFallbacks {
            toggle
                .toggleStyle(OffscreenSwitchToggleStyle())
        } else {
            toggle
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private var launchAtLoginToggle: some View {
        let toggle = Toggle(
            "Launch at Login",
            isOn: Binding(
                get: { model.launchAtLogin },
                set: { actions.onToggleLaunchAtLogin($0) }
            )
        )
        .labelsHidden()

        if usesOffscreenControlFallbacks {
            toggle
                .toggleStyle(OffscreenSwitchToggleStyle())
        } else {
            toggle
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// Drawn switch used exclusively during offscreen `ImageRenderer` captures because
/// AppKit-backed `.toggleStyle(.switch)` cannot render into an offscreen bitmap.
private struct OffscreenSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(configuration.isOn ? Color.accentColor : Color.primary.opacity(0.18))
                    .frame(width: 28, height: 16)

                Circle()
                    .fill(Color.white)
                    .overlay(
                        Circle()
                            .stroke(Color.black.opacity(0.14), lineWidth: 0.5)
                    )
                    .frame(width: 12, height: 12)
                    .padding(2)
            }
            .animation(.easeInOut(duration: 0.14), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}
