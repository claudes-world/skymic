// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import MicLinkCore
import Observation
import SwiftUI

// MARK: - Observable View State (Fine-Grained Observation for Minimal Redraws)

public struct IslandHitRegions: Equatable, Sendable {
    public var muteButtonRect: CGRect = .zero
    public var menuButtonRect: CGRect = .zero

    public init(muteButtonRect: CGRect = .zero, menuButtonRect: CGRect = .zero) {
        self.muteButtonRect = muteButtonRect
        self.menuButtonRect = menuButtonRect
    }
}

public enum IslandPressedControl: Equatable, Sendable {
    case none
    case mute
    case menu
}

@MainActor
@Observable
public final class FloatingIslandViewState {
    public var model: IslandModel
    public var isExpanded: Bool
    public var waveBars: [Double]
    public var reduceMotion: Bool
    public var pressedControl: IslandPressedControl
    @ObservationIgnored public var hitRegions: IslandHitRegions

    public init(
        model: IslandModel = IslandModel.from(MacReceiverModel()),
        isExpanded: Bool = false,
        waveBars: [Double] = Array(repeating: 0.0, count: IslandWaveEngine.barCount),
        reduceMotion: Bool = false,
        pressedControl: IslandPressedControl = .none,
        hitRegions: IslandHitRegions = IslandHitRegions()
    ) {
        self.model = model
        self.isExpanded = isExpanded
        self.waveBars = waveBars
        self.reduceMotion = reduceMotion
        self.pressedControl = pressedControl
        self.hitRegions = hitRegions
    }
}

/// Interaction callbacks from the SkyMic floating island view into its controller / composer.
public struct FloatingIslandCallbacks: Sendable {
    public var onToggleExpanded: @MainActor () -> Void
    public var onRequestMute: @MainActor (ExplicitMuteRequest) -> Void
    public var onOpenMenuBar: @MainActor () -> Void
    public var onDragBegan: @MainActor () -> Void
    public var onDragMoved: @MainActor () -> Void
    public var onDragEnded: @MainActor () -> Void

    public init(
        onToggleExpanded: @escaping @MainActor () -> Void = {},
        onRequestMute: @escaping @MainActor (ExplicitMuteRequest) -> Void = { _ in },
        onOpenMenuBar: @escaping @MainActor () -> Void = {},
        onDragBegan: @escaping @MainActor () -> Void = {},
        onDragMoved: @escaping @MainActor () -> Void = {},
        onDragEnded: @escaping @MainActor () -> Void = {}
    ) {
        self.onToggleExpanded = onToggleExpanded
        self.onRequestMute = onRequestMute
        self.onOpenMenuBar = onOpenMenuBar
        self.onDragBegan = onDragBegan
        self.onDragMoved = onDragMoved
        self.onDragEnded = onDragEnded
    }

    public static let noop = FloatingIslandCallbacks()
}

// MARK: - SkyMic Floating Island Root View

/// Borderless floating SkyMic island rendered inside the non-activating `NSPanel`.
/// Designed for clear legibility on both light and dark wallpapers and at 1x/2x Jump Desktop scales.
public struct FloatingIslandView: View {
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion

    public let viewState: FloatingIslandViewState
    public let callbacks: FloatingIslandCallbacks
    public let handlesPointerEventsInHost: Bool

    @State private var isDragging: Bool = false

    public init(
        viewState: FloatingIslandViewState,
        callbacks: FloatingIslandCallbacks = .noop,
        handlesPointerEventsInHost: Bool = false
    ) {
        self.viewState = viewState
        self.callbacks = callbacks
        self.handlesPointerEventsInHost = handlesPointerEventsInHost
    }

    private var effectiveReduceMotion: Bool {
        viewState.reduceMotion || envReduceMotion
    }

    private var cornerRadius: CGFloat {
        viewState.isExpanded
            ? IslandGeometryCalculator.largeCornerRadius
            : IslandGeometryCalculator.smallCornerRadius
    }

    private var borderTint: Color {
        switch viewState.model.visualState {
        case .live(impaired: true):
            return Color(red: 1.0, green: 0.68, blue: 0.18).opacity(0.36)
        case .muted:
            return Color(red: 1.0, green: 0.65, blue: 0.12).opacity(0.44)
        case .muteUnknown:
            return Color(red: 1.0, green: 0.72, blue: 0.18).opacity(0.52)
        case .paused:
            return Color(red: 1.0, green: 0.68, blue: 0.18).opacity(0.36)
        case .reconnecting(isInitialConnect: false):
            return Color(red: 1.0, green: 0.68, blue: 0.18).opacity(0.36)
        case .reconnecting(isInitialConnect: true):
            return Color(red: 0.42, green: 0.82, blue: 1.0).opacity(0.36)
        case .outputProblem:
            return Color(red: 1.0, green: 0.32, blue: 0.28).opacity(0.46)
        case .live(impaired: false), .hidden:
            return Color.white.opacity(0.24)
        }
    }

    public var body: some View {
        Group {
            if viewState.isExpanded {
                expandedContent
            } else {
                compactContent
            }
        }
        .coordinateSpace(name: "skymicIslandRoot")
        .background(islandSurface)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            borderTint,
                            Color.white.opacity(0.09),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.0
                )
        )
        .onPreferenceChange(IslandMuteRectPreferenceKey.self) { rect in
            viewState.hitRegions.muteButtonRect = rect
        }
        .onPreferenceChange(IslandMenuRectPreferenceKey.self) { rect in
            viewState.hitRegions.menuButtonRect = rect
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(viewState.model.accessibilitySummary)
    }

    // MARK: - Island Material Surface

    private var islandSurface: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.125, green: 0.128, blue: 0.145).opacity(0.95),
                    Color(red: 0.068, green: 0.070, blue: 0.082).opacity(0.97),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            // Subtle top specular sheen for crisp visual separation on both light and dark wallpapers.
            LinearGradient(
                colors: [
                    Color.white.opacity(0.08),
                    Color.clear,
                ],
                startPoint: .top,
                endPoint: .center
            )
        }
    }

    // MARK: - Small Compact Pill

    private var compactContent: some View {
        Button {
            callbacks.onToggleExpanded()
        } label: {
            HStack(spacing: 8) {
                switch viewState.model.visualState {
                case .live(let impaired):
                    liveRecordingDot(size: 9, impaired: impaired)
                    IslandWaveformBarsView(
                        viewState: viewState,
                        barRange: IslandWaveEngine.smallBarRange,
                        barWidth: 3.0,
                        barSpacing: 3.0,
                        minBarHeight: 3.0,
                        maxBarHeight: 16.0,
                        activeColor: Color.white.opacity(0.95),
                        inactiveColor: Color.white.opacity(0.36)
                    )

                case .muted:
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.66, blue: 0.14))
                    Text("Muted")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()

                case .muteUnknown:
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.18))
                    Text("Mute unknown")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                    IslandWaveformBarsView(
                        viewState: viewState,
                        barRange: IslandWaveEngine.smallBarRange,
                        barWidth: 3.0,
                        barSpacing: 2.5,
                        minBarHeight: 3.0,
                        maxBarHeight: 15.0,
                        activeColor: Color(red: 1.0, green: 0.80, blue: 0.32),
                        inactiveColor: Color.white.opacity(0.30)
                    )

                case .paused:
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.68, blue: 0.18))
                    Text("Paused")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()

                case .reconnecting(let isInitialConnect):
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(
                            isInitialConnect
                                ? Color(red: 0.42, green: 0.82, blue: 1.0)
                                : Color(red: 1.0, green: 0.68, blue: 0.18)
                        )
                    Text(isInitialConnect ? "Connecting" : "Reconnecting")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()

                case .outputProblem:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.34, blue: 0.30))
                    Text("No Output")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()

                case .hidden:
                    EmptyView()
                }
            }
            .padding(.horizontal, 13)
            .frame(height: IslandGeometryCalculator.smallHeight)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!handlesPointerEventsInHost)
        .gesture(horizontalDragGesture)
        .accessibilityLabel(viewState.model.accessibilitySummary)
        .accessibilityHint("Expands SkyMic controls")
    }

    // MARK: - Large Expanded Control Card

    private var expandedContent: some View {
        let headerStatusText: String = (viewState.model.visualState == .muteUnknown)
            ? "Unconfirmed from device"
            : viewState.model.statusTitle

        return VStack(alignment: .leading, spacing: 10) {
            // Header row: tapping collapses back to small; dragging slides along the top edge.
            // Native Button exposes a genuine AXButton collapse action to VoiceOver
            // even when AppKit handles pointer events in production (`NonActivatingIslandHostingView`).
            Button {
                callbacks.onToggleExpanded()
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    headerStateBadge

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(alignment: .center, spacing: 6) {
                            Text(viewState.model.deviceName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            statusPillBadge
                        }

                        Text(headerStatusText)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.78))
                            .lineLimit(1)
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 6)

                    if viewState.model.showsLiveWaves {
                        IslandWaveformBarsView(
                            viewState: viewState,
                            barRange: 0..<IslandWaveEngine.barCount,
                            barWidth: 3.5,
                            barSpacing: 3.5,
                            minBarHeight: 3.5,
                            maxBarHeight: 24.0,
                            activeColor: viewState.model.visualState == .muteUnknown
                                ? Color(red: 1.0, green: 0.80, blue: 0.32)
                                : Color.white.opacity(0.95),
                            inactiveColor: Color.white.opacity(0.28)
                        )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!handlesPointerEventsInHost)
            .gesture(horizontalDragGesture)
            .accessibilityLabel(Self.expandedHeaderCollapseLabel)
            .accessibilityValue("\(viewState.model.deviceName), \(viewState.model.statusTitle)")
            .accessibilityHint(Self.expandedHeaderCollapseHint)

            // Contextual plain-language status note, mute timeout error, or disabled reason.
            if let errorText = viewState.model.muteControl.errorMessage {
                inlineNoticeRow(
                    symbol: "exclamationmark.circle.fill",
                    tint: Color(red: 1.0, green: 0.42, blue: 0.38),
                    text: errorText,
                    fill: Color(red: 1.0, green: 0.30, blue: 0.26).opacity(0.16)
                )
            } else if !viewState.model.muteControl.canToggle,
                      let reason = viewState.model.muteControl.disabledReason
            {
                inlineNoticeRow(
                    symbol: "info.circle.fill",
                    tint: Color.white.opacity(0.68),
                    text: reason,
                    fill: Color.white.opacity(0.08)
                )
            } else if shouldShowSubtitleInExpanded,
                      let subtitle = viewState.model.statusSubtitle
            {
                Text(subtitle)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }

            // Finger-friendly Jump Desktop action bar (>= 44 pt hit targets: 48 pt height).
            HStack(spacing: 8) {
                muteActionButton
                openMenuBarButton
            }
        }
        .padding(12)
        .frame(width: IslandGeometryCalculator.largeWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var shouldShowSubtitleInExpanded: Bool {
        switch viewState.model.visualState {
        case .live(impaired: true), .muteUnknown, .paused, .reconnecting, .outputProblem:
            return true
        case .live(impaired: false):
            return viewState.model.isReplacementInProgress
        case .muted, .hidden:
            return false
        }
    }

    private var headerStateBadge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(headerBadgeBackground)
                .frame(width: 36, height: 36)

            switch viewState.model.visualState {
            case .live(let impaired):
                ZStack {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.23, blue: 0.19).opacity(0.28))
                        .frame(width: 18, height: 18)
                    liveRecordingDot(size: 10, impaired: impaired)
                }
            case .muted:
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.66, blue: 0.14))
            case .muteUnknown:
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.18))
            case .paused:
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.68, blue: 0.18))
            case .reconnecting(let isInitialConnect):
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        isInitialConnect
                            ? Color(red: 0.42, green: 0.82, blue: 1.0)
                            : Color(red: 1.0, green: 0.68, blue: 0.18)
                    )
            case .outputProblem:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.34, blue: 0.30))
            case .hidden:
                EmptyView()
            }
        }
    }

    private var headerBadgeBackground: Color {
        switch viewState.model.visualState {
        case .live:
            return Color(red: 1.0, green: 0.23, blue: 0.19).opacity(0.20)
        case .muted, .muteUnknown, .paused:
            return Color(red: 1.0, green: 0.62, blue: 0.08).opacity(0.18)
        case .reconnecting(let isInitialConnect):
            return isInitialConnect
                ? Color(red: 0.24, green: 0.66, blue: 1.0).opacity(0.18)
                : Color(red: 1.0, green: 0.62, blue: 0.08).opacity(0.18)
        case .outputProblem:
            return Color(red: 1.0, green: 0.27, blue: 0.23).opacity(0.20)
        case .hidden:
            return Color.white.opacity(0.10)
        }
    }

    private var statusPillBadge: some View {
        let accent = statusPillAccent
        return Text(viewState.model.statusBadge)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(accent)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(accent.opacity(0.18))
            )
            .fixedSize()
    }

    private var statusPillAccent: Color {
        switch viewState.model.visualState {
        case .live(impaired: false):
            return Color(red: 0.30, green: 0.88, blue: 0.48)
        case .live(impaired: true), .muted, .muteUnknown, .paused:
            return Color(red: 1.0, green: 0.70, blue: 0.22)
        case .reconnecting(let isInitialConnect):
            return isInitialConnect
                ? Color(red: 0.45, green: 0.82, blue: 1.0)
                : Color(red: 1.0, green: 0.70, blue: 0.22)
        case .outputProblem:
            return Color(red: 1.0, green: 0.42, blue: 0.38)
        case .hidden:
            return Color.white.opacity(0.65)
        }
    }

    private func inlineNoticeRow(symbol: String, tint: Color, text: String, fill: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.88))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(fill)
        )
    }

    private struct MuteButtonStyleSpec {
        let symbolName: String
        let labelText: String
        let fill: Color
        let foreground: Color
        let stroke: Color
    }

    private func muteButtonStyle(for ctrl: RemoteMuteControlState) -> MuteButtonStyleSpec {
        let targetIsMute = ctrl.buttonTargetMuted
        if ctrl.isPending {
            let muting = ctrl.pendingDesiredMuted ?? targetIsMute
            return MuteButtonStyleSpec(
                symbolName: "ellipsis.circle",
                labelText: muting ? "Muting…" : "Unmuting…",
                fill: muting
                    ? Color(red: 1.0, green: 0.68, blue: 0.18).opacity(0.18)
                    : Color(red: 0.30, green: 0.85, blue: 0.50).opacity(0.16),
                foreground: Color.white.opacity(0.92),
                stroke: muting
                    ? Color(red: 1.0, green: 0.72, blue: 0.24).opacity(0.38)
                    : Color(red: 0.35, green: 0.88, blue: 0.55).opacity(0.36)
            )
        } else if !ctrl.canToggle {
            return MuteButtonStyleSpec(
                symbolName: targetIsMute ? "mic.slash.fill" : "mic.fill",
                labelText: targetIsMute ? "Mute" : "Unmute",
                fill: Color.white.opacity(0.06),
                foreground: Color.white.opacity(0.46),
                stroke: Color.white.opacity(0.12)
            )
        } else if !targetIsMute {
            return MuteButtonStyleSpec(
                symbolName: "mic.fill",
                labelText: "Unmute",
                fill: Color(red: 1.0, green: 0.64, blue: 0.12),
                foreground: Color(red: 0.08, green: 0.08, blue: 0.09),
                stroke: Color(red: 1.0, green: 0.78, blue: 0.36).opacity(0.65)
            )
        } else {
            return MuteButtonStyleSpec(
                symbolName: "mic.slash.fill",
                labelText: "Mute",
                fill: Color.white.opacity(0.15),
                foreground: Color.white,
                stroke: Color.white.opacity(0.24)
            )
        }
    }

    /// Pure accessibility descriptors shared by SwiftUI VoiceOver modifiers and unit tests.
    public static let expandedHeaderCollapseLabel = "Collapse SkyMic island"
    public static let expandedHeaderCollapseHint = "Collapses the SkyMic floating island"

    public static func muteButtonAccessibilityLabel(for ctrl: RemoteMuteControlState) -> String {
        let targetIsMute = ctrl.buttonTargetMuted
        if ctrl.isPending {
            let muting = ctrl.pendingDesiredMuted ?? targetIsMute
            return "\(muting ? "Muting…" : "Unmuting…") — Waiting for device confirmation"
        }
        let actionWord = targetIsMute ? "Mute" : "Unmute"
        if !ctrl.canToggle {
            let reason = ctrl.disabledReason ?? "Unavailable"
            return "\(actionWord) — \(reason)"
        }
        return actionWord
    }

    @ViewBuilder
    private var muteActionButton: some View {
        let ctrl = viewState.model.muteControl
        let isDisabled = !ctrl.canToggle || ctrl.isPending
        let style = muteButtonStyle(for: ctrl)
        let explicitReq = ctrl.explicitRequest
        let disabledReason = ctrl.isPending
            ? "Waiting for device confirmation"
            : (ctrl.disabledReason ?? "Unavailable")
        let a11yLabel = Self.muteButtonAccessibilityLabel(for: ctrl)

        let isPressed = (viewState.pressedControl == .mute && !isDisabled)
        let buttonBody = HStack(spacing: 7) {
            Image(systemName: style.symbolName)
                .font(.system(size: 14.5, weight: .semibold))
            Text(style.labelText)
                .font(.system(size: 14, weight: .semibold))
        }
        .foregroundStyle(style.foreground)
        .frame(maxWidth: .infinity, minHeight: 48)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isPressed ? style.fill.opacity(0.78) : style.fill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(style.stroke, lineWidth: 1.0)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: IslandMuteRectPreferenceKey.self,
                    value: geo.frame(in: .named("skymicIslandRoot"))
                )
            }
        )

        if isDisabled {
            // Real disabled Button exposes native NSAccessibility disabled state (AXEnabled == false)
            // and announces the exact reason for unavailability.
            Button {} label: {
                buttonBody
            }
            .buttonStyle(.plain)
            .disabled(true)
            .accessibilityLabel(a11yLabel)
            .accessibilityValue(disabledReason)
            .accessibilityHint(disabledReason)
        } else {
            // Real Button exposes native AXButton to VoiceOver; in production (`handlesPointerEventsInHost: true`),
            // `NonActivatingIslandHostingView.hitTest` claims pointer events so mouse clicks never double-fire.
            Button {
                callbacks.onRequestMute(explicitReq)
            } label: {
                buttonBody
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!handlesPointerEventsInHost)
            .accessibilityLabel(style.labelText)
            .accessibilityHint(explicitReq.desiredMuted ? "Mutes device microphone in SkyMic" : "Unmutes device microphone in SkyMic")
        }
    }

    @ViewBuilder
    private var openMenuBarButton: some View {
        let isPressed = (viewState.pressedControl == .menu)
        let menuBody = Image(systemName: "slider.horizontal.3")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(isPressed ? 0.24 : 0.14))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1.0)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: IslandMenuRectPreferenceKey.self,
                        value: geo.frame(in: .named("skymicIslandRoot"))
                    )
                }
            )

        Button {
            callbacks.onOpenMenuBar()
        } label: {
            menuBody
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!handlesPointerEventsInHost)
        .help("Open SkyMic menu")
        .accessibilityLabel("Open SkyMic menu")
    }

    private func liveRecordingDot(size: CGFloat, impaired: Bool) -> some View {
        ZStack {
            Circle()
                .fill(Color(red: 1.0, green: 0.23, blue: 0.19))
                .frame(width: size, height: size)
            Circle()
                .strokeBorder(
                    impaired
                        ? Color(red: 1.0, green: 0.72, blue: 0.20).opacity(0.90)
                        : Color(red: 1.0, green: 0.56, blue: 0.52).opacity(0.55),
                    lineWidth: impaired ? 1.5 : 1.0
                )
                .frame(width: size, height: size)
        }
    }

    // MARK: - Top-Edge Horizontal Drag Gesture

    private var horizontalDragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { _ in
                guard !handlesPointerEventsInHost else { return }
                if !isDragging {
                    isDragging = true
                    callbacks.onDragBegan()
                }
                callbacks.onDragMoved()
            }
            .onEnded { _ in
                guard !handlesPointerEventsInHost else { return }
                if isDragging {
                    isDragging = false
                    callbacks.onDragEnded()
                }
            }
    }
}

// MARK: - Isolated Waveform Bars Subview (Only Subview Invalidated on 30 Hz Level Updates)

/// Separate leaf view observing ONLY `viewState.waveBars` so real-audio level ticks never
/// re-evaluate the rest of `FloatingIslandView`.
public struct IslandWaveformBarsView: View {
    public let viewState: FloatingIslandViewState
    public let barRange: Range<Int>
    public let barWidth: CGFloat
    public let barSpacing: CGFloat
    public let minBarHeight: CGFloat
    public let maxBarHeight: CGFloat
    public let activeColor: Color
    public let inactiveColor: Color

    public init(
        viewState: FloatingIslandViewState,
        barRange: Range<Int>,
        barWidth: CGFloat,
        barSpacing: CGFloat,
        minBarHeight: CGFloat,
        maxBarHeight: CGFloat,
        activeColor: Color,
        inactiveColor: Color
    ) {
        self.viewState = viewState
        self.barRange = barRange
        self.barWidth = barWidth
        self.barSpacing = barSpacing
        self.minBarHeight = minBarHeight
        self.maxBarHeight = maxBarHeight
        self.activeColor = activeColor
        self.inactiveColor = inactiveColor
    }

    public var body: some View {
        let bars = viewState.waveBars
        let isLive = viewState.model.showsLiveWaves
        HStack(alignment: .center, spacing: barSpacing) {
            ForEach(barRange, id: \.self) { index in
                let value = (isLive && index < bars.count) ? min(max(bars[index], 0.0), 1.0) : 0.0
                let height = (minBarHeight + (maxBarHeight - minBarHeight) * CGFloat(value)).rounded(.toNearestOrAwayFromZero)
                Capsule(style: .continuous)
                    .fill(value > 0.01 ? activeColor : inactiveColor)
                    .frame(width: barWidth, height: max(minBarHeight, height))
            }
        }
        .frame(height: maxBarHeight, alignment: .center)
        .accessibilityHidden(true)
    }
}

// MARK: - Preview / Screenshot Frame (Light & Dark Desktop Wallpapers at 1x & 2x)

/// Renders the SkyMic floating island beneath a realistic macOS menu bar on either a light or
/// dark desktop wallpaper so every state can be inspected visually at 1x and 2x resolutions.
public struct FloatingIslandPreviewFrame: View {
    public enum Backdrop: String, CaseIterable, Sendable {
        case light
        case dark
    }

    public let model: IslandModel
    public let isExpanded: Bool
    public let waveBars: [Double]
    public let backdrop: Backdrop

    public init(
        model: IslandModel,
        isExpanded: Bool,
        waveBars: [Double],
        backdrop: Backdrop
    ) {
        self.model = model
        self.isExpanded = isExpanded
        self.waveBars = waveBars
        self.backdrop = backdrop
    }

    public var body: some View {
        let state = FloatingIslandViewState(
            model: model,
            isExpanded: isExpanded,
            waveBars: waveBars,
            reduceMotion: true
        )
        let frameWidth: CGFloat = isExpanded ? 404 : 260
        let frameHeight: CGFloat = isExpanded ? 240 : 104

        ZStack(alignment: .top) {
            wallpaperBackground

            VStack(spacing: IslandGeometryCalculator.topMargin) {
                simulatedMenuBar
                FloatingIslandView(viewState: state)
                    .shadow(
                        color: Color.black.opacity(backdrop == .light ? 0.24 : 0.55),
                        radius: isExpanded ? 18 : 10,
                        x: 0,
                        y: isExpanded ? 8 : 4
                    )
                Spacer(minLength: 0)
            }
        }
        .frame(width: frameWidth, height: frameHeight)
        .environment(\.colorScheme, backdrop == .dark ? .dark : .light)
    }

    private var wallpaperBackground: some View {
        Group {
            if backdrop == .light {
                LinearGradient(
                    colors: [
                        Color(red: 0.90, green: 0.94, blue: 0.98),
                        Color(red: 0.96, green: 0.95, blue: 0.93),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.10, blue: 0.15),
                        Color(red: 0.04, green: 0.05, blue: 0.08),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }

    private var simulatedMenuBar: some View {
        HStack {
            Text("SkyMic")
                .font(.system(size: 11.5, weight: .semibold))
            Spacer()
            Text("14:30")
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
        }
        .foregroundStyle(backdrop == .light ? Color.black.opacity(0.82) : Color.white.opacity(0.88))
        .padding(.horizontal, 14)
        .frame(height: 24)
        .background(
            backdrop == .light
                ? Color.white.opacity(0.76)
                : Color.black.opacity(0.46)
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(backdrop == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.10))
                .frame(height: 0.5)
        }
    }
}

private struct IslandMuteRectPreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty { value = next }
    }
}

private struct IslandMenuRectPreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty { value = next }
    }
}
