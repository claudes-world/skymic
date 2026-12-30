// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Horizontal segmented input level meter following standard macOS audio utility styling.
public struct AudioLevelMeterView: View {
    public let levelDBFS: Double?
    public let isLive: Bool
    public let inactiveLabel: String?

    private let segmentCount = 24

    public init(levelDBFS: Double?, isLive: Bool, inactiveLabel: String? = nil) {
        self.levelDBFS = levelDBFS
        self.isLive = isLive
        self.inactiveLabel = inactiveLabel
    }

    private var normalizedLevel: Double {
        guard isLive, let levelDBFS, levelDBFS.isFinite else { return 0 }
        let clamped = min(max(levelDBFS, -60.0), 0.0)
        return (clamped + 60.0) / 60.0
    }

    private var activeSegments: Int {
        guard normalizedLevel > 0 else { return 0 }
        return max(1, Int((normalizedLevel * Double(segmentCount)).rounded(.up)))
    }

    private var readoutText: String {
        if isLive, let levelDBFS, levelDBFS.isFinite {
            if levelDBFS <= -60.0 {
                return "-∞ dBFS"
            }
            return String(format: "%.0f dBFS", levelDBFS.rounded())
        }
        if let inactiveLabel, !inactiveLabel.isEmpty {
            return inactiveLabel
        }
        return "—"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Input Level")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(readoutText)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isLive ? .primary : .secondary)
            }

            HStack(spacing: 2.5) {
                ForEach(0..<segmentCount, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(segmentColor(for: index))
                        .frame(height: 8)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Input Level")
            .accessibilityValue(readoutText)
        }
    }

    private func segmentColor(for index: Int) -> Color {
        guard index < activeSegments else {
            return Color.primary.opacity(0.09)
        }
        let ratio = Double(index + 1) / Double(segmentCount)
        if ratio > 0.88 {
            return Color.red
        }
        if ratio > 0.70 {
            return Color.orange
        }
        return Color.green
    }
}
