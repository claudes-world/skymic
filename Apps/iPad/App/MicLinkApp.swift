// SPDX-License-Identifier: MIT

import SwiftUI

@main
struct MicLinkApp: App {
    @State private var composer = iPadAppComposer()

    var body: some Scene {
        WindowGroup {
            LinkedSenderView(
                model: composer.effectiveModel,
                actions: composer.senderActions,
                floatingHostView: composer.floatingHostViewBuilder
            )
                .sheet(
                    isPresented: $composer.isPairingPresented,
                    onDismiss: { composer.handlePairingSheetDismissed() }
                ) {
                    PairingView(model: composer.pairingModel, actions: composer.pairingActions)
                }
                .sheet(isPresented: $composer.isDiagnosticsPresented) {
                    SenderDiagnosticsView(
                        text: composer.diagnosticsText,
                        onRefresh: { composer.refreshDiagnosticsText() },
                        onClose: { composer.isDiagnosticsPresented = false }
                    )
                }
                .sheet(isPresented: $composer.isCaptureDiagnosticsPresented) {
                    LinkedCaptureDiagnosticsView(
                        observer: composer.linkedCaptureDiagnostics,
                        onRefresh: { composer.refreshCaptureDiagnostics() },
                        onDone: { composer.isCaptureDiagnosticsPresented = false }
                    )
                }
        }
    }
}
