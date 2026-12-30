// SPDX-License-Identifier: MIT

import MicLinkCore
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class PreviewSenderStore {
    var model: iPadSenderModel
    var isPairingPresented: Bool = false
    var pairingModel: PairingFlowModel = SenderStateCatalog.pairingEntryEmpty

    private var draftAddress: String = ""
    private var draftCode: String = ""

    init(initialModel: iPadSenderModel = SenderStateCatalog.stoppedReady) {
        self.model = initialModel
    }

    func start() {
        guard model.canStart, let mac = model.pairedMac else { return }
        let confirmedMac = PairedMacSummary(
            revision: mac.revision,
            name: mac.name,
            endpoint: mac.endpoint,
            pendingMacConfirmation: false
        )
        model = iPadSenderModel(
            pairedMac: confirmedMac,
            wanted: true,
            foreground: true,
            muted: model.muted,
            everConnected: true,
            capture: .running,
            inputLevelDBFS: -18.0,
            connectionPhase: .connected,
            activeLink: SenderStateCatalog.healthyLink,
            recoveryReason: nil,
            haltReason: nil,
            storeErrorMessage: nil,
            networkQuality: SenderStateCatalog.goodNetwork,
            settings: model.settings
        )
    }

    func stop() {
        guard model.canStop else { return }
        model = iPadSenderModel(
            pairedMac: model.pairedMac,
            wanted: false,
            foreground: true,
            muted: model.muted,
            everConnected: false,
            capture: .off,
            inputLevelDBFS: nil,
            connectionPhase: model.pairedMac == nil ? .unpaired : .stopped,
            activeLink: nil,
            recoveryReason: nil,
            haltReason: nil,
            storeErrorMessage: nil,
            networkQuality: .empty,
            settings: model.settings
        )
    }

    func setMute(_ muted: Bool) {
        model = iPadSenderModel(
            pairedMac: model.pairedMac,
            wanted: model.wanted,
            foreground: model.foreground,
            muted: muted,
            everConnected: model.everConnected,
            capture: model.capture,
            inputLevelDBFS: model.inputLevelDBFS,
            connectionPhase: model.connectionPhase,
            activeLink: model.activeLink,
            recoveryReason: model.recoveryReason,
            haltReason: model.haltReason,
            storeErrorMessage: model.storeErrorMessage,
            networkQuality: model.networkQuality,
            settings: model.settings
        )
    }

    func updateVoiceProcessing(_ value: VoiceProcessing) {
        var nextSettings = model.settings
        nextSettings.voiceProcessing = value
        applySettings(nextSettings)
    }

    func updateBluetoothMic(_ enabled: Bool) {
        var nextSettings = model.settings
        nextSettings.bluetoothMic = enabled
        applySettings(nextSettings)
    }

    private func applySettings(_ settings: CaptureSettings) {
        model = iPadSenderModel(
            pairedMac: model.pairedMac,
            wanted: model.wanted,
            foreground: model.foreground,
            muted: model.muted,
            everConnected: model.everConnected,
            capture: model.capture,
            inputLevelDBFS: model.inputLevelDBFS,
            connectionPhase: model.connectionPhase,
            activeLink: model.activeLink,
            recoveryReason: model.recoveryReason,
            haltReason: model.haltReason,
            storeErrorMessage: model.storeErrorMessage,
            networkQuality: model.networkQuality,
            settings: settings
        )
    }

    func dismissNotice() {
        model = iPadSenderModel(
            pairedMac: model.pairedMac,
            wanted: model.wanted,
            foreground: model.foreground,
            muted: model.muted,
            everConnected: model.everConnected,
            capture: model.capture,
            inputLevelDBFS: model.inputLevelDBFS,
            connectionPhase: model.connectionPhase,
            activeLink: model.activeLink,
            recoveryReason: model.recoveryReason,
            haltReason: model.haltReason,
            storeErrorMessage: nil,
            networkQuality: model.networkQuality,
            settings: model.settings
        )
    }

    func removePairedMac() {
        model = iPadSenderModel(
            pairedMac: nil,
            wanted: false,
            foreground: true,
            muted: model.muted,
            everConnected: false,
            capture: .off,
            inputLevelDBFS: nil,
            connectionPhase: .unpaired,
            activeLink: nil,
            recoveryReason: nil,
            haltReason: nil,
            storeErrorMessage: nil,
            networkQuality: .empty,
            settings: model.settings
        )
    }

    // MARK: - Pairing Flow

    func openPairing() {
        draftAddress = ""
        draftCode = ""
        pairingModel = PairingFlowModel(
            step: .entry(addressText: "", codeText: ""),
            replacingMacName: model.pairedMac?.name
        )
        isPairingPresented = true
    }

    func pasteWholeLine(_ raw: String) {
        switch PairingFlowModel.parseWholeLine(raw) {
        case .success(let parsed):
            draftAddress = parsed.usedDefaultPort ? parsed.endpoint.host : parsed.endpoint.canonicalString
            draftCode = parsed.code.formatted
            pairingModel = PairingFlowModel(
                step: .entry(
                    addressText: draftAddress,
                    codeText: draftCode,
                    validationError: nil,
                    pasteNotice: "Pasted address and code from clipboard."
                ),
                replacingMacName: model.pairedMac?.name
            )
        case .failure(let error):
            pairingModel = PairingFlowModel(
                step: .entry(
                    addressText: draftAddress,
                    codeText: draftCode,
                    validationError: error,
                    pasteNotice: nil
                ),
                replacingMacName: model.pairedMac?.name
            )
        }
    }

    func submitEntry(address: String, code: String) {
        draftAddress = address
        draftCode = code
        switch PairingFlowModel.validateTyped(address: address, code: code) {
        case .success(let parsed):
            pairingModel = PairingFlowModel(
                step: .confirmingDestination(
                    endpoint: parsed.endpoint,
                    usedDefaultPort: parsed.usedDefaultPort
                ),
                replacingMacName: model.pairedMac?.name
            )
        case .failure(let error):
            pairingModel = PairingFlowModel(
                step: .entry(
                    addressText: address,
                    codeText: code,
                    validationError: error,
                    pasteNotice: nil
                ),
                replacingMacName: model.pairedMac?.name
            )
        }
    }

    func editDestination() {
        pairingModel = PairingFlowModel(
            step: .entry(
                addressText: draftAddress,
                codeText: draftCode,
                validationError: nil,
                pasteNotice: nil
            ),
            replacingMacName: model.pairedMac?.name
        )
    }

    func confirmDestination(_ endpoint: PairingEndpoint) {
        let newMac = PairedMacSummary(
            revision: UUID(),
            name: "Mac Studio",
            endpoint: endpoint.canonicalString,
            pendingMacConfirmation: false
        )
        model = iPadSenderModel(
            pairedMac: newMac,
            wanted: false,
            foreground: true,
            muted: model.muted,
            everConnected: false,
            capture: .off,
            inputLevelDBFS: nil,
            connectionPhase: .stopped,
            activeLink: nil,
            recoveryReason: nil,
            haltReason: nil,
            storeErrorMessage: nil,
            networkQuality: .empty,
            settings: model.settings
        )
        pairingModel = PairingFlowModel(
            step: .result(.paired(macName: newMac.name, endpoint: newMac.endpoint)),
            replacingMacName: nil
        )
    }

    func retryPairing() {
        editDestination()
    }

    func closePairing() {
        isPairingPresented = false
    }
}

/// Standalone preview entry point for the linked iPad/iPhone screens.
/// Drives `LinkedSenderView` and `PairingView` from plain models with no networking or audio code.
@main
struct MicLinkiPadPreviewApp: App {
    @State private var store = PreviewSenderStore()

    var body: some Scene {
        WindowGroup {
            LinkedSenderView(model: store.model, actions: senderActions)
                .sheet(isPresented: $store.isPairingPresented) {
                    PairingView(model: store.pairingModel, actions: pairingActions)
                }
        }
    }

    private var senderActions: LinkedSenderActions {
        LinkedSenderActions(
            onStart: { store.start() },
            onStop: { store.stop() },
            onSetMute: { store.setMute($0.targetMuted) },
            onOpenPairing: { store.openPairing() },
            onRemovePairedMac: { store.removePairedMac() },
            onOpenSettings: {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            },
            onChangeVoiceProcessing: { store.updateVoiceProcessing($0) },
            onToggleBluetoothMic: { store.updateBluetoothMic($0) },
            onDismissNotice: { store.dismissNotice() }
        )
    }

    private var pairingActions: PairingFlowActions {
        PairingFlowActions(
            onPasteLine: { store.pasteWholeLine($0) },
            onSubmitEntry: { address, code in store.submitEntry(address: address, code: code) },
            onConfirmDestination: { store.confirmDestination($0) },
            onEditDestination: { store.editDestination() },
            onCancelPairing: { store.closePairing() },
            onRetryPairing: { store.retryPairing() },
            onFinishPairing: { store.closePairing() }
        )
    }
}
