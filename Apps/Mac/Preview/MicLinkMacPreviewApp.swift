// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class PreviewReceiverStore {
    var model: MacReceiverModel
    var pairingSheet: PairingSheetModel
    private var usingAlternateCode = false

    init(initialModel: MacReceiverModel = ReceiverStateCatalog.waitingForDevice) {
        self.model = initialModel
        self.pairingSheet = ReceiverStateCatalog.pairingActive
    }

    func openPairing() {
        let code = usingAlternateCode
            ? ReceiverStateCatalog.alternatePairingCode
            : ReceiverStateCatalog.primaryPairingCode
        if let endpoint = model.listenerEndpointText {
            pairingSheet = PairingSheetModel(
                status: .active(endpoint: endpoint, code: code, remainingSeconds: 600),
                replacingDeviceName: model.pairedDevice?.name,
                copiedToClipboard: false
            )
        } else {
            pairingSheet = ReceiverStateCatalog.pairingUnavailable
        }
    }

    func regeneratePairingCode() {
        usingAlternateCode.toggle()
        openPairing()
    }

    func copyPairingText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        pairingSheet = PairingSheetModel(
            status: pairingSheet.status,
            replacingDeviceName: pairingSheet.replacingDeviceName,
            copiedToClipboard: true
        )
    }

    func removePairedDevice() {
        model = MacReceiverModel(
            asleep: model.asleep,
            listener: model.listener,
            output: .stopped,
            connection: .idle,
            replacement: .none,
            pairedDevice: nil,
            telemetry: .empty,
            microphonePermission: model.microphonePermission,
            boundaryViolations: model.boundaryViolations,
            statusMessage: nil,
            launchAtLogin: model.launchAtLogin,
            pairingSheet: nil
        )
    }

    func acknowledgePermissionExplanation() {
        model = MacReceiverModel(
            asleep: model.asleep,
            listener: model.listener,
            output: model.output,
            connection: model.connection,
            replacement: model.replacement,
            pairedDevice: model.pairedDevice,
            telemetry: model.telemetry,
            microphonePermission: .granted,
            boundaryViolations: model.boundaryViolations,
            statusMessage: model.statusMessage,
            launchAtLogin: model.launchAtLogin,
            pairingSheet: model.pairingSheet
        )
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        model = MacReceiverModel(
            asleep: model.asleep,
            listener: model.listener,
            output: model.output,
            connection: model.connection,
            replacement: model.replacement,
            pairedDevice: model.pairedDevice,
            telemetry: model.telemetry,
            microphonePermission: model.microphonePermission,
            boundaryViolations: model.boundaryViolations,
            statusMessage: model.statusMessage,
            launchAtLogin: enabled,
            showIsland: model.showIsland,
            pairingSheet: model.pairingSheet
        )
    }

    func setShowIsland(_ enabled: Bool) {
        model = MacReceiverModel(
            asleep: model.asleep,
            listener: model.listener,
            output: model.output,
            connection: model.connection,
            replacement: model.replacement,
            pairedDevice: model.pairedDevice,
            telemetry: model.telemetry,
            microphonePermission: model.microphonePermission,
            boundaryViolations: model.boundaryViolations,
            statusMessage: model.statusMessage,
            launchAtLogin: model.launchAtLogin,
            showIsland: enabled,
            pairingSheet: model.pairingSheet
        )
    }
}

/// Standalone preview entry point for SkyMic on macOS.
/// Drives the menu bar popover, pairing sheet, and microphone permission explanation
/// directly from `MacReceiverModel` with no networking or audio code.
@main
struct MicLinkMacPreviewApp: App {
    @State private var store = PreviewReceiverStore()
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    private static let pairingWindowID = "pairing"
    private static let permissionWindowID = "microphone-permission"

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(model: store.model, actions: popoverActions)
        } label: {
            MenuBarIconView(state: store.model.iconState)
        }
        .menuBarExtraStyle(.window)

        Window("Pair iPad or iPhone", id: Self.pairingWindowID) {
            PairingSheetView(
                model: store.pairingSheet,
                outputDeviceName: store.model.outputDeviceName,
                actions: sheetActions
            )
        }
        .windowResizability(.contentSize)

        Window("Microphone Access", id: Self.permissionWindowID) {
            MicrophonePermissionView(
                outputDeviceName: store.model.outputDeviceName,
                actions: permissionSheetActions
            )
        }
        .windowResizability(.contentSize)
    }

    private var popoverActions: MacReceiverActions {
        MacReceiverActions(
            onOpenPairing: {
                store.openPairing()
                openWindow(id: Self.pairingWindowID)
                NSApplication.shared.activate(ignoringOtherApps: true)
            },
            onRemovePairedDevice: {
                store.removePairedDevice()
            },
            onRequestMicrophoneAccess: {
                openWindow(id: Self.permissionWindowID)
                NSApplication.shared.activate(ignoringOtherApps: true)
            },
            onOpenMicrophoneSettings: {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            },
            onToggleLaunchAtLogin: { enabled in
                store.setLaunchAtLogin(enabled)
            },
            onToggleShowIsland: { enabled in
                store.setShowIsland(enabled)
            },
            onQuit: {
                NSApplication.shared.terminate(nil)
            }
        )
    }

    private var sheetActions: MacReceiverActions {
        MacReceiverActions(
            onCopyPairingText: { text in
                store.copyPairingText(text)
            },
            onRegeneratePairingCode: {
                store.regeneratePairingCode()
            },
            onClosePairingSheet: {
                dismissWindow(id: Self.pairingWindowID)
            }
        )
    }

    private var permissionSheetActions: MacReceiverActions {
        MacReceiverActions(
            onRequestMicrophoneAccess: {
                store.acknowledgePermissionExplanation()
                dismissWindow(id: Self.permissionWindowID)
            },
            onDismissPermissionPrompt: {
                dismissWindow(id: Self.permissionWindowID)
            }
        )
    }
}
