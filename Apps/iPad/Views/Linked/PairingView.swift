// SPDX-License-Identifier: MIT

import MicLinkCore
import SwiftUI
import UIKit

/// Stock SwiftUI pairing flow supporting typed address + code or pasting the whole line from the Mac,
/// mandatory destination address confirmation before connecting, and clear outcomes.
public struct PairingView: View {
    public let model: PairingFlowModel
    public let actions: PairingFlowActions

    @State private var addressDraft: String = ""
    @State private var codeDraft: String = ""

    public init(model: PairingFlowModel, actions: PairingFlowActions = .noop) {
        self.model = model
        self.actions = actions
        if case let .entry(addressText, codeText, _, _) = model.step {
            _addressDraft = State(initialValue: addressText)
            _codeDraft = State(initialValue: codeText)
        }
    }

    public var body: some View {
        NavigationStack {
            Form {
                switch model.step {
                case let .entry(addressText, codeText, validationError, pasteNotice):
                    entrySections(
                        modelAddress: addressText,
                        modelCode: codeText,
                        validationError: validationError,
                        pasteNotice: pasteNotice
                    )
                case let .confirmingDestination(endpoint, usedDefaultPort):
                    confirmDestinationSections(
                        endpoint: endpoint,
                        usedDefaultPort: usedDefaultPort
                    )
                case let .connecting(endpoint):
                    connectingSections(endpoint: endpoint)
                case let .result(result):
                    resultSections(result: result)
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                toolbarContent
            }
            .onChange(of: model.step) { _, newStep in
                if case let .entry(addressText, codeText, _, _) = newStep {
                    if addressDraft != addressText {
                        addressDraft = addressText
                    }
                    if codeDraft != codeText {
                        codeDraft = codeText
                    }
                }
            }
        }
    }

    private var navigationTitle: String {
        switch model.step {
        case .entry:
            return "Pair Mac"
        case .confirmingDestination:
            return "Confirm Address"
        case .connecting:
            return "Pairing"
        case .result:
            return "Pairing Result"
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        switch model.step {
        case .entry, .confirmingDestination, .connecting:
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    actions.onCancelPairing()
                }
            }
        case .result(let result):
            if result.isSuccess {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        actions.onFinishPairing()
                    }
                }
            } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        actions.onCancelPairing()
                    }
                }
            }
        }
    }

    // MARK: - Step 1: Typed Entry or Whole-Line Paste

    @ViewBuilder
    private func entrySections(
        modelAddress: String,
        modelCode: String,
        validationError: PairingValidationError?,
        pasteNotice: String?
    ) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text("On your Mac, open SkyMic and choose Pair Device. Paste the line it shows, or type the address and code below.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    let pasted = UIPasteboard.general.string ?? ""
                    handlePastedWholeLine(pasted)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.clipboard")
                        Text("Paste Address and Code")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                if let pasteNotice, !pasteNotice.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                        Text(pasteNotice)
                    }
                    .font(.footnote)
                    .foregroundStyle(.green)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Paste from Mac")
        }

        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mac Tailscale Address")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("100.100.42.8 or 100.100.42.8:47611", text: $addressDraft)
                    .font(.body.monospaced())
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: addressDraft) { _, newValue in
                        if newValue.contains(" "), case .success(let parsed) = PairingFlowModel.parseWholeLine(newValue) {
                            addressDraft = parsed.usedDefaultPort ? parsed.endpoint.host : parsed.endpoint.canonicalString
                            codeDraft = parsed.code.formatted
                            actions.onPasteLine(newValue)
                        }
                    }
            }
            .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text("Pairing Code")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("XXXX-XXXX-XXXX", text: $codeDraft)
                    .font(.body.monospaced())
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
            }
            .padding(.vertical, 2)

            if let validationError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(validationError.message)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.footnote)
                .foregroundStyle(.red)
            }
        } header: {
            Text("Address and Code")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Port defaults to \(String(Timing.defaultPort)) if omitted. Only Tailscale IPv4 addresses (100.64.0.0/10) are accepted.")
                if let replacing = model.replacingMacName, !replacing.isEmpty {
                    Text("Pairing a new Mac replaces \(replacing) once verification finishes.")
                }
            }
        }

        Section {
            Button {
                let effectiveAddress = addressDraft.isEmpty ? modelAddress : addressDraft
                let effectiveCode = codeDraft.isEmpty ? modelCode : codeDraft
                actions.onSubmitEntry(effectiveAddress, effectiveCode)
            } label: {
                Text("Continue")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .padding(.vertical, 2)
        }
    }

    private func handlePastedWholeLine(_ raw: String) {
        if case .success(let parsed) = PairingFlowModel.parseWholeLine(raw) {
            addressDraft = parsed.usedDefaultPort ? parsed.endpoint.host : parsed.endpoint.canonicalString
            codeDraft = parsed.code.formatted
        }
        actions.onPasteLine(raw)
    }

    // MARK: - Step 2: Confirm Destination Address Before Connecting

    @ViewBuilder
    private func confirmDestinationSections(
        endpoint: PairingEndpoint,
        usedDefaultPort: Bool
    ) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .accessibilityHidden(true)
                    Text("Confirm Mac Address")
                }
                .font(.headline)
                .foregroundStyle(.primary)

                Text("Check that this address matches the Tailscale address shown in SkyMic on your Mac before connecting.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(endpoint.canonicalString)
                    .font(.title3.weight(.semibold).monospaced())
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
                    .padding(.horizontal, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(.tertiarySystemFill))
                    )
            }
            .padding(.vertical, 4)

            LabeledContent("Tailscale Address") {
                Text(endpoint.host)
                    .font(.body.monospaced())
            }

            LabeledContent("Port") {
                Text(usedDefaultPort ? "\(String(endpoint.port)) (default)" : String(endpoint.port))
                    .font(.body.monospaced())
            }
        }

        if let replacing = model.replacingMacName, !replacing.isEmpty {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                        .font(.body.weight(.semibold))
                        .accessibilityHidden(true)
                    Text("Once verified, this replaces \(replacing). Your current pairing stays active if pairing is cancelled or fails.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
        }

        Section {
            VStack(spacing: 10) {
                Button {
                    actions.onConfirmDestination(endpoint)
                } label: {
                    Text("Confirm and Pair")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    actions.onEditDestination()
                } label: {
                    Text("Edit Address")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Step 3: Connecting

    @ViewBuilder
    private func connectingSections(endpoint: PairingEndpoint) -> some View {
        Section {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)

                Text("Pairing with Mac…")
                    .font(.headline)

                Text(endpoint.canonicalString)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)

                Text("Checking the pairing code over Tailscale.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }

        Section {
            Button("Cancel", role: .cancel) {
                actions.onCancelPairing()
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Step 4: Clear Results

    @ViewBuilder
    private func resultSections(result: PairingResult) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: result.symbolName)
                        .font(.title2)
                        .foregroundStyle(result.tone.foregroundColor)
                        .accessibilityHidden(true)

                    Text(result.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let endpoint = result.endpointDisplay {
                    Text(endpoint)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }

                Text(result.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6)
        }

        Section {
            VStack(spacing: 10) {
                Button {
                    if result.isSuccess {
                        actions.onFinishPairing()
                    } else if result.needsMetadataRetry {
                        actions.onRetryMetadataRefresh()
                    } else {
                        actions.onRetryPairing()
                    }
                } label: {
                    Text(result.primaryActionTitle)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                if !result.isSuccess {
                    Button {
                        actions.onCancelPairing()
                    } label: {
                        Text("Close")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        }
    }
}
