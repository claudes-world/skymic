// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// In-memory diagnostics window for the Mac receiver app.
/// Displays monotonic state transitions, connect steps, packet counts, and BlackHole output
/// level and dominant pitch (measured strictly on output pull samples, zero input side).
struct ReceiverDiagnosticsView: View {
    let text: String
    let onRefresh: () -> Void
    let onClose: () -> Void

    @Environment(\.usesOffscreenControlFallbacks) private var usesOffscreenControlFallbacks
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("SkyMic Diagnostics")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("Refresh") {
                    onRefresh()
                }
                .controlSize(.small)

                Button(copied ? "Copied" : "Copy Text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Group {
                if usesOffscreenControlFallbacks {
                    Text(text.isEmpty ? "No diagnostic entries yet." : text)
                        .font(.system(size: 10.5, design: .monospaced))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(10)
                        .clipped()
                } else {
                    ScrollView {
                        Text(text.isEmpty ? "No diagnostic entries yet." : text)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(10)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(.separator, lineWidth: 0.75)
            )

            HStack {
                Text("Kept in memory only. Contains no audio, codes, or keys.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close") {
                    onClose()
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
    }
}
