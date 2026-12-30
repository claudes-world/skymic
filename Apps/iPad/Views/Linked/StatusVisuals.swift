// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit

public extension IndicatorTone {
    var foregroundColor: Color {
        switch self {
        case .live:
            return .green
        case .active:
            return .accentColor
        case .neutral:
            return .secondary
        case .caution, .warning:
            return .orange
        case .critical:
            return .red
        }
    }

    var badgeBackground: Color {
        switch self {
        case .live:
            return Color.green.opacity(0.16)
        case .active:
            return Color.accentColor.opacity(0.15)
        case .neutral:
            return Color(.tertiarySystemFill)
        case .caution, .warning:
            return Color.orange.opacity(0.16)
        case .critical:
            return Color.red.opacity(0.16)
        }
    }
}

/// Compact system-styled capsule pill displaying the current high-level state.
public struct StatusPillView: View {
    public let text: String
    public let tone: IndicatorTone

    public init(text: String, tone: IndicatorTone) {
        self.text = text
        self.tone = tone
    }

    public var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tone.foregroundColor)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tone == .neutral ? .secondary : tone.foregroundColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(tone.badgeBackground)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Plain-language status banner telling the user what happened and the one thing they can do.
public struct GuidanceBannerView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public let banner: GuidanceBanner
    public let onAction: (GuidanceAction) -> Void

    public init(banner: GuidanceBanner, onAction: @escaping (GuidanceAction) -> Void) {
        self.banner = banner
        self.onAction = onAction
    }

    private var resolvedSymbolName: String {
        if banner.symbolName == "ipad", UIDevice.current.userInterfaceIdiom == .phone {
            return "iphone"
        }
        return banner.symbolName
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: resolvedSymbolName)
                            .foregroundStyle(banner.tone.foregroundColor)
                            .font(.body.weight(.semibold))
                            .accessibilityHidden(true)

                        Text(banner.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(banner.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: resolvedSymbolName)
                        .foregroundStyle(banner.tone.foregroundColor)
                        .font(.body.weight(.semibold))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(banner.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(banner.message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let action = banner.action {
                Button {
                    onAction(action)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: action.symbolName)
                        Text(action.buttonTitle)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint((action == .dismissNotice || banner.tone == .neutral) ? nil : banner.tone.foregroundColor)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}
