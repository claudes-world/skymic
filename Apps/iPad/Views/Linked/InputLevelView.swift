// SPDX-License-Identifier: MIT

import SwiftUI

/// Stock SwiftUI input level meter that adapts cleanly from Slide Over to Accessibility Large Text.
public struct InputLevelView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public let model: iPadSenderModel

    public init(model: iPadSenderModel) {
        self.model = model
    }

    private var barTint: Color {
        if model.muted {
            return .orange
        }
        if model.isSending {
            return .green
        }
        return .accentColor
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Input Level")
                        .font(.subheadline)
                    Text(model.inputLevelReadout)
                        .font(.subheadline)
                        .foregroundStyle(model.muted ? .orange : .secondary)
                        .monospacedDigit()
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text("Input Level")
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    Text(model.inputLevelReadout)
                        .font(.subheadline)
                        .foregroundStyle(model.muted ? .orange : .secondary)
                        .monospacedDigit()
                }
            }

            ProgressView(value: model.normalizedInputLevel)
                .tint(barTint)
                .accessibilityLabel("Input Level")
                .accessibilityValue(model.inputLevelReadout)
        }
        .padding(.vertical, 2)
    }
}
