// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit

/// In-memory connection diagnostics view for the linked iPad app.
/// Displays monotonic state transitions, connect steps, packet counts, and codec summary,
/// and exports plain text to the clipboard without ever writing audio or secrets to disk.
struct SenderDiagnosticsView: View {
    let text: String
    let onRefresh: () -> Void
    let onClose: () -> Void

    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    Text(text.isEmpty ? "No diagnostic entries yet." : text)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding()
                }
            }
            .navigationTitle("Connection Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        onClose()
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")

                    Button {
                        UIPasteboard.general.string = text
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy Text", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                }
            }
        }
    }
}
