// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Presents a menu bar popover beneath a compact macOS menu bar header strip so both
/// the active state icon and the full popover can be inspected together when rendered.
public struct MenuBarStatePreviewFrame: View {
    public let model: MacReceiverModel
    public let colorScheme: ColorScheme
    public let actions: MacReceiverActions

    public init(
        model: MacReceiverModel,
        colorScheme: ColorScheme = .light,
        actions: MacReceiverActions = .noop
    ) {
        self.model = model
        self.colorScheme = colorScheme
        self.actions = actions
    }

    public var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            menuBarStrip

            MenuBarPopoverView(model: model, actions: actions)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(.separator, lineWidth: 1)
                )
        }
        .padding(16)
        .background(previewBackdrop)
        .environment(\.colorScheme, colorScheme)
    }

    private var previewBackdrop: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            Color(nsColor: .tertiarySystemFill)
        }
    }

    private var menuBarStrip: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.bar)
            HStack(spacing: 10) {
                Text("Menu Bar")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 6) {
                    MenuBarIconView(state: model.iconState)
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.30 : 0.16))
                )
                Text("14:30")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
        }
        .frame(width: 332, height: 28)
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }
}

/// Presents a standalone macOS sheet view inside a clean rounded sheet frame for rendering.
public struct SheetPreviewFrame<Content: View>: View {
    public let colorScheme: ColorScheme
    private let content: Content

    public init(colorScheme: ColorScheme = .light, @ViewBuilder content: () -> Content) {
        self.colorScheme = colorScheme
        self.content = content()
    }

    public var body: some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(.separator, lineWidth: 1)
            )
            .padding(16)
            .background(
                ZStack {
                    Color(nsColor: .windowBackgroundColor)
                    Color(nsColor: .tertiarySystemFill)
                }
            )
            .environment(\.colorScheme, colorScheme)
    }
}
