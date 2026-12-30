// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Menu bar status icon rendered in `MenuBarExtra` for each receiver state.
public struct MenuBarIconView: View {
    public let state: MenuBarIconState
    public let accessibilityLabelOverride: String?

    public init(state: MenuBarIconState, accessibilityLabelOverride: String? = nil) {
        self.state = state
        self.accessibilityLabelOverride = accessibilityLabelOverride
    }

    public var body: some View {
        Image(systemName: state.symbolName)
            .font(.system(size: 14, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .accessibilityLabel(accessibilityLabelOverride ?? state.accessibilityLabel)
    }
}

/// Shared visual tone color mapping following standard macOS semantic accents.
public extension StatusTone {
    var foregroundColor: Color {
        switch self {
        case .live:
            return Color.green
        case .active:
            return Color.accentColor
        case .neutral:
            return Color.secondary
        case .caution:
            return Color.orange
        case .warning:
            return Color.orange
        case .critical:
            return Color.red
        }
    }

    var badgeBackground: Color {
        switch self {
        case .live:
            return Color.green.opacity(0.14)
        case .active:
            return Color.accentColor.opacity(0.14)
        case .neutral:
            return Color.secondary.opacity(0.12)
        case .caution:
            return Color.orange.opacity(0.14)
        case .warning:
            return Color.orange.opacity(0.16)
        case .critical:
            return Color.red.opacity(0.14)
        }
    }

    var bannerBackground: Color {
        switch self {
        case .live:
            return Color.green.opacity(0.09)
        case .active:
            return Color.accentColor.opacity(0.09)
        case .neutral:
            return Color.secondary.opacity(0.08)
        case .caution:
            return Color.orange.opacity(0.10)
        case .warning:
            return Color.orange.opacity(0.11)
        case .critical:
            return Color.red.opacity(0.10)
        }
    }
}

/// Header icon badge reflecting the current menu bar icon state and tone.
public struct StatusIconBadge: View {
    public let state: MenuBarIconState
    public let tone: StatusTone

    public init(state: MenuBarIconState, tone: StatusTone) {
        self.state = state
        self.tone = tone
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tone.badgeBackground)
                .frame(width: 32, height: 32)
            Image(systemName: state.symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tone.foregroundColor)
        }
    }
}

/// Compact showcase of all menu bar icons across Light and Dark macOS menu bar bars.
public struct MenuBarIconCatalogView: View {
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("SkyMic Menu Bar Icons")
                .font(.system(size: 15, weight: .semibold))

            iconStrip(title: "Light Menu Bar", dark: false)
            iconStrip(title: "Dark Menu Bar", dark: true)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), alignment: .leading),
                    GridItem(.flexible(), alignment: .leading),
                    GridItem(.flexible(), alignment: .leading),
                ],
                spacing: 8
            ) {
                ForEach(MenuBarIconState.allCases, id: \.self) { state in
                    HStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(nsColor: .quaternarySystemFill))
                                .frame(width: 26, height: 26)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(.separator, lineWidth: 0.5)
                                )
                            MenuBarIconView(state: state)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(state.shortLabel)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                            Text(state.symbolName)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 720)
        .background(.windowBackground)
    }

    private func iconStrip(title: String, dark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.bar)
                HStack(spacing: 0) {
                    ForEach(MenuBarIconState.allCases, id: \.self) { state in
                        VStack(spacing: 3) {
                            MenuBarIconView(state: state)
                                .foregroundStyle(.primary)
                                .frame(height: 18)
                            Text(state.shortLabel)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 6)
            }
            .fixedSize(horizontal: false, vertical: true)
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(.separator, lineWidth: 0.75)
            )
            .environment(\.colorScheme, dark ? .dark : .light)
        }
    }
}
