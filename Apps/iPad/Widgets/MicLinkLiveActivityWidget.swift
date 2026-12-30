// SPDX-License-Identifier: MIT
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct MicLinkLiveActivityWidget: Widget {
    private static let openAppURL = URL(string: "skymic://open")!

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MicLinkActivityAttributes.self) { context in
            let unavailable = context.isStale || context.state.micState == .unavailable
            Group {
                if unavailable {
                    MicLinkUnavailableLockScreenView(
                        isStale: context.isStale,
                        title: context.isStale ? "Live Controls Unavailable" : context.state.statusTitle
                    )
                } else {
                    MicLinkLockScreenView(
                        sessionID: context.attributes.sessionID,
                        state: context.state
                    )
                }
            }
            .activityBackgroundTint(Color.black.opacity(0.86))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(Self.openAppURL)
        } dynamicIsland: { context in
            let unavailable = context.isStale || context.state.micState == .unavailable

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if unavailable {
                        MicIndicatorGlyph(micState: .unavailable, size: .expandedBadge)
                            .padding(.leading, 6)
                    } else {
                        HStack(spacing: 6) {
                            MicIndicatorGlyph(micState: context.state.micState, size: .expandedBadge)
                            Text(context.state.shortBadgeText)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(context.state.micAccentColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .padding(.leading, 4)
                    }
                }

                DynamicIslandExpandedRegion(.trailing) {
                    if !unavailable && context.state.micState == .live {
                        LiveTrailingVisualView(state: context.state, style: .expanded)
                            .padding(.trailing, 4)
                    }
                }

                DynamicIslandExpandedRegion(.center) {
                    if unavailable {
                        VStack(spacing: 2) {
                            Text(context.isStale ? "Live Controls Unavailable" : context.state.statusTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text("Open SkyMic to check your microphone")
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.76))
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                        .padding(.top, 2)
                    } else {
                        VStack(spacing: 2) {
                            Text(context.state.statusTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text(context.state.connectionStatus)
                                .font(.caption)
                                .foregroundStyle(context.state.subtitleColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            if context.state.isUnmuteDisabled {
                                HStack(spacing: 4) {
                                    Image(systemName: "pause.circle.fill")
                                        .font(.caption2)
                                    Text("Resume microphone to unmute")
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundStyle(LiveActivityPalette.amber)
                                .padding(.top, 1)
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                DynamicIslandExpandedRegion(.bottom) {
                    if unavailable {
                        OpenSkyMicLinkButton()
                            .padding(.top, 6)
                            .padding(.horizontal, 4)
                            .padding(.bottom, 2)
                    } else {
                        HStack(spacing: 10) {
                            LiveActivityMuteButton(
                                sessionID: context.attributes.sessionID,
                                state: context.state
                            )

                            if context.state.showFloatingWindowButton {
                                LiveActivityFloatingWindowButton(
                                    sessionID: context.attributes.sessionID
                                )
                            }
                        }
                        .padding(.top, 6)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 2)
                    }
                }
            } compactLeading: {
                if unavailable {
                    MicIndicatorGlyph(micState: .unavailable, size: .compact)
                        .padding(.leading, 2)
                } else {
                    MicIndicatorGlyph(micState: context.state.micState, size: .compact)
                        .padding(.leading, 2)
                }
            } compactTrailing: {
                if unavailable {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .padding(.trailing, 3)
                        .accessibilityLabel("Open SkyMic")
                } else {
                    CompactTrailingView(state: context.state)
                        .padding(.trailing, 2)
                }
            } minimal: {
                MicIndicatorGlyph(
                    micState: unavailable ? .unavailable : context.state.micState,
                    size: .minimal
                )
            }
            .widgetURL(Self.openAppURL)
            .keylineTint(unavailable ? Color.white.opacity(0.35) : context.state.keylineColor)
        }
    }
}

// MARK: - Lock Screen / Banner Views (iPhone and iPad)

private struct MicLinkLockScreenView: View {
    let sessionID: UUID
    let state: MicLinkActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    Circle()
                        .fill(state.micAccentColor.opacity(0.20))
                        .frame(width: 34, height: 34)
                    MicIndicatorGlyph(micState: state.micState, size: .lockScreen)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.statusTitle)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Text(state.connectionStatus)
                        .font(.subheadline)
                        .foregroundStyle(state.subtitleColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    if state.isUnmuteDisabled {
                        HStack(spacing: 4) {
                            Image(systemName: "pause.circle.fill")
                                .font(.caption)
                            Text("Resume microphone to unmute")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .foregroundStyle(LiveActivityPalette.amber)
                        .padding(.top, 1)
                    }
                }

                Spacer(minLength: 8)

                if state.micState == .live {
                    LiveTrailingVisualView(state: state, style: .lockScreen)
                }
            }

            HStack(spacing: 10) {
                LiveActivityMuteButton(
                    sessionID: sessionID,
                    state: state
                )

                if state.showFloatingWindowButton {
                    LiveActivityFloatingWindowButton(
                        sessionID: sessionID
                    )
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

/// Replaces the entire stale/ended presentation with an explicit unavailable state and
/// an Open SkyMic link, suppressing historical levels, definitive mute indications, and controls.
private struct MicLinkUnavailableLockScreenView: View {
    let isStale: Bool
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.14))
                        .frame(width: 34, height: 34)
                    MicIndicatorGlyph(micState: .unavailable, size: .lockScreen)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text("Open SkyMic to check your microphone")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                }
            }

            OpenSkyMicLinkButton()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

// MARK: - Shared Controls

private struct OpenSkyMicLinkButton: View {
    var body: some View {
        Link(destination: URL(string: "skymic://open")!) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 14, weight: .semibold))
                Text("Open SkyMic")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.18))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
            )
        }
        .accessibilityLabel("Open SkyMic")
    }
}

private struct LiveActivityMuteButton: View {
    let sessionID: UUID
    let state: MicLinkActivityAttributes.ContentState

    private var desiredMuted: Bool {
        !state.isMuted
    }

    private var title: String {
        state.isMuted ? "Unmute" : "Mute"
    }

    private var symbolName: String {
        state.isMuted ? "mic.fill" : "mic.slash.fill"
    }

    private var backgroundColor: Color {
        if state.isUnmuteDisabled {
            return Color.white.opacity(0.08)
        }
        if state.isMuted {
            return .orange
        }
        return Color.red.opacity(0.28)
    }

    private var foregroundColor: Color {
        if state.isUnmuteDisabled {
            return Color.white.opacity(0.42)
        }
        return state.isMuted ? .black : .white
    }

    private var borderColor: Color {
        if state.isUnmuteDisabled {
            return Color.white.opacity(0.16)
        }
        if state.isMuted {
            return Color.orange.opacity(0.95)
        }
        return Color.red.opacity(0.65)
    }

    @ViewBuilder
    private var buttonLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: symbolName)
                .font(.system(size: 15, weight: .semibold))
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .foregroundStyle(foregroundColor)
        .frame(maxWidth: .infinity)
        .frame(height: 40)
        .background(
            Capsule(style: .continuous)
                .fill(backgroundColor)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
    }

    var body: some View {
        // Disable Unmute during confirmed pauses (no interactive intent attached).
        if state.isUnmuteDisabled {
            buttonLabel
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Unmute microphone unavailable")
                .accessibilityHint("Microphone must resume before unmuting")
        } else {
            Button(
                intent: SetMuteLiveActivityIntent(
                    sessionID: sessionID,
                    desiredMuted: desiredMuted,
                    expectedMuteOrder: state.isMuted ? state.muteOrder : nil
                )
            ) {
                buttonLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.isMuted ? "Unmute microphone" : "Mute microphone")
        }
    }
}

private struct LiveActivityFloatingWindowButton: View {
    let sessionID: UUID

    var body: some View {
        Button(intent: OpenFloatingWindowLiveActivityIntent(sessionID: sessionID)) {
            HStack(spacing: 6) {
                Image(systemName: "pip.enter")
                    .font(.system(size: 14, weight: .semibold))
                Text("Floating window")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.16))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Floating window")
    }
}

// MARK: - Compact Trailing & Live Wave / Elapsed Timer Views

private struct CompactTrailingView: View {
    let state: MicLinkActivityAttributes.ContentState

    var body: some View {
        switch state.micState {
        case .live:
            LiveTrailingVisualView(state: state, style: .compact)
        case .muted:
            Text("Muted")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .lineLimit(1)
        case .paused:
            Text("Paused")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(LiveActivityPalette.amber)
                .lineLimit(1)
        case .waiting:
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(LiveActivityPalette.amber)
                .accessibilityLabel(state.shortBadgeText)
        case .unavailable:
            Image(systemName: "arrow.up.forward.app")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.75))
                .accessibilityLabel("Open SkyMic")
        }
    }
}

private struct LiveTrailingVisualView: View {
    enum Style {
        case compact
        case expanded
        case lockScreen
    }

    let state: MicLinkActivityAttributes.ContentState
    let style: Style

    var body: some View {
        if state.useElapsedTimer {
            SessionElapsedTimerView(startedAt: state.sessionStartedAt, style: style)
        } else {
            SoundWaveBarsView(levels: state.levelBars, style: style)
        }
    }
}

/// Replaces sound waves after 120 updates with the session running time beside the
/// microphone symbol using SwiftUI's native `.timer` style (requires zero ActivityKit updates).
private struct SessionElapsedTimerView: View {
    let startedAt: Date
    let style: LiveTrailingVisualView.Style

    private var iconSize: CGFloat {
        switch style {
        case .compact: return 10.5
        case .expanded: return 12.0
        case .lockScreen: return 13.5
        }
    }

    private var fontSize: CGFloat {
        switch style {
        case .compact: return 11.5
        case .expanded: return 13.5
        case .lockScreen: return 15.0
        }
    }

    private var timerWidth: CGFloat {
        switch style {
        case .compact: return 34.0
        case .expanded: return 44.0
        case .lockScreen: return 50.0
        }
    }

    var body: some View {
        HStack(spacing: style == .compact ? 3 : 4) {
            Image(systemName: "mic.fill")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(.red)
            Text(startedAt, style: .timer)
                .font(.system(size: fontSize, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .frame(width: timerWidth, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Session running time")
    }
}

// MARK: - Visual Affordance Components (Distinct Shapes + Level Bars)

private enum LiveActivityPalette {
    /// Warm amber shared by Paused and Connecting/Recovering/Waiting (distinct from orange Muted).
    static let amber = Color(red: 1.0, green: 0.78, blue: 0.18)
}

private struct MicIndicatorGlyph: View {
    enum Size {
        case compact
        case minimal
        case expandedBadge
        case lockScreen
    }

    let micState: MicLinkActivityAttributes.ContentState.MicVisualState
    let size: Size

    var body: some View {
        switch micState {
        case .live:
            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.32))
                    .frame(width: outerDotSize, height: outerDotSize)
                Circle()
                    .fill(Color.red)
                    .frame(width: innerDotSize, height: innerDotSize)
            }
            .accessibilityLabel("Microphone live")

        case .muted:
            Image(systemName: "mic.slash.fill")
                .font(.system(size: iconPointSize, weight: .bold))
                .foregroundStyle(.orange)
                .accessibilityLabel("Microphone muted")

        case .paused:
            Image(systemName: "pause.fill")
                .font(.system(size: pausePointSize, weight: .bold))
                .foregroundStyle(LiveActivityPalette.amber)
                .accessibilityLabel("Microphone paused")

        case .waiting:
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: waitingPointSize, weight: .bold))
                .foregroundStyle(LiveActivityPalette.amber)
                .accessibilityLabel("Connecting or waiting for Mac")

        case .unavailable:
            Image(systemName: "mic.badge.xmark")
                .font(.system(size: iconPointSize, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.72))
                .accessibilityLabel("Live controls unavailable")
        }
    }

    private var innerDotSize: CGFloat {
        switch size {
        case .compact: return 9.5
        case .minimal: return 9.0
        case .expandedBadge: return 9.5
        case .lockScreen: return 12.0
        }
    }

    private var outerDotSize: CGFloat {
        switch size {
        case .compact: return 14.5
        case .minimal: return 14.0
        case .expandedBadge: return 14.5
        case .lockScreen: return 19.0
        }
    }

    private var iconPointSize: CGFloat {
        switch size {
        case .compact: return 13.0
        case .minimal: return 12.0
        case .expandedBadge: return 13.0
        case .lockScreen: return 15.5
        }
    }

    private var pausePointSize: CGFloat {
        switch size {
        case .compact: return 12.0
        case .minimal: return 11.5
        case .expandedBadge: return 12.5
        case .lockScreen: return 15.0
        }
    }

    private var waitingPointSize: CGFloat {
        switch size {
        case .compact: return 12.0
        case .minimal: return 11.5
        case .expandedBadge: return 12.5
        case .lockScreen: return 15.0
        }
    }
}

private struct SoundWaveBarsView: View {
    let levels: [UInt8]
    let style: LiveTrailingVisualView.Style

    private var displayedLevels: [UInt8] {
        let normalized = MicLinkActivityAttributes.ContentState.normalizedBars(levels)
        switch style {
        case .compact:
            // Compact trailing uses 5 crisp bars so it stays well within the pill width.
            return Array(normalized.suffix(5))
        case .expanded, .lockScreen:
            return normalized
        }
    }

    private var barWidth: CGFloat {
        switch style {
        case .compact: return 2.5
        case .expanded: return 3.2
        case .lockScreen: return 3.5
        }
    }

    private var barSpacing: CGFloat {
        switch style {
        case .compact: return 2.0
        case .expanded: return 2.8
        case .lockScreen: return 3.0
        }
    }

    private var maxHeight: CGFloat {
        switch style {
        case .compact: return 14.0
        case .expanded: return 20.0
        case .lockScreen: return 24.0
        }
    }

    private var minHeight: CGFloat {
        switch style {
        case .compact: return 2.5
        case .expanded: return 3.0
        case .lockScreen: return 3.5
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: barSpacing) {
            ForEach(Array(displayedLevels.enumerated()), id: \.offset) { _, level in
                let isActiveBar = (level > 0)
                let fraction = isActiveBar
                    ? CGFloat(level) / CGFloat(MicLinkActivityAttributes.ContentState.maxBarLevel)
                    : 0.0
                let height = minHeight + (maxHeight - minHeight) * fraction

                Capsule(style: .continuous)
                    .fill(isActiveBar ? Color(red: 1.0, green: 0.36, blue: 0.32) : Color.white.opacity(0.32))
                    .frame(width: barWidth, height: height)
            }
        }
        .frame(height: maxHeight, alignment: .center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(levels.allSatisfy({ $0 == 0 }) ? "Audio level silent" : "Audio level active")
    }
}

// MARK: - ContentState Presentation Helpers

private extension MicLinkActivityAttributes.ContentState {
    var micAccentColor: Color {
        switch micState {
        case .live: return .red
        case .muted: return .orange
        case .paused, .waiting: return LiveActivityPalette.amber
        case .unavailable: return Color.white.opacity(0.72)
        }
    }

    var keylineColor: Color {
        switch micState {
        case .live: return .red
        case .muted: return .orange
        case .paused, .waiting: return LiveActivityPalette.amber
        case .unavailable: return Color.white.opacity(0.35)
        }
    }

    var subtitleColor: Color {
        switch statusTone {
        case .live: return Color(red: 0.42, green: 0.95, blue: 0.58)
        case .active: return Color.white.opacity(0.84)
        case .caution, .warning: return LiveActivityPalette.amber
        case .critical: return Color(red: 1.0, green: 0.48, blue: 0.44)
        case .neutral: return Color.white.opacity(0.76)
        }
    }
}
